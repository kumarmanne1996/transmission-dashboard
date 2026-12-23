#!/bin/bash
set -e

# ============================================================
# PART 1: Transmission Setup (with all permission fixes)
# ============================================================

REAL_USER="${SUDO_USER:-$USER}"
USER_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
DOWNLOAD_DIR="$USER_HOME/Downloads"
INCOMPLETE_DIR="$DOWNLOAD_DIR/incomplete"
CONFIG_FILE="/etc/transmission-daemon/settings.json"
RESUME_DIR="/var/lib/transmission-daemon/.config/transmission-daemon/resume"

echo "=== [1/6] Installing dependencies ==="
if ! command -v python3 &>/dev/null; then
    apt update && apt install -y python3
fi
apt update
apt install -y transmission-cli python3-pip python3-venv sqlite3 curl

echo "=== [2/6] Configuring Transmission ==="
systemctl stop transmission-daemon 2>/dev/null || true

if [ ! -f "$CONFIG_FILE" ]; then
    systemctl start transmission-daemon
    sleep 2
    systemctl stop transmission-daemon
fi

# Home directory traversal (fixes Permission denied 13)
chmod 755 "$USER_HOME"

# Create download dirs
mkdir -p "$DOWNLOAD_DIR" "$INCOMPLETE_DIR"

# Recursive permission fix for all subfolders/files
chown -R debian-transmission:debian-transmission "$DOWNLOAD_DIR"
find "$DOWNLOAD_DIR" -type d -exec chmod 777 {} \;
find "$DOWNLOAD_DIR" -type f -exec chmod 777 {} \;
chmod g+s "$DOWNLOAD_DIR"

# Clean stale resume files (fixes "No data found")
if [ -d "$RESUME_DIR" ]; then
    for f in "$RESUME_DIR"/*.resume; do
        [ -f "$f" ] || continue
        python3 - "$f" "$DOWNLOAD_DIR" <<'PYEOF'
import json, sys
path, dl_dir = sys.argv[1], sys.argv[2]
try:
    with open(path, 'r') as fh:
        data = json.load(fh)
    data['download-dir'] = dl_dir
    with open(path, 'w') as fh:
        json.dump(data, fh)
except Exception:
    pass
PYEOF
    done
    chown -R debian-transmission:debian-transmission "$RESUME_DIR"
fi

# Update settings.json
python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" "$INCOMPLETE_DIR" <<'EOF'
import json, sys
path, dl_dir, inc_dir = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, 'r') as f:
    cfg = json.load(f)
cfg['rpc-authentication-required'] = False
cfg['rpc-username'] = ''
cfg['rpc-password'] = ''
cfg['rpc-whitelist-enabled'] = False
cfg['rpc-whitelist'] = '0.0.0.0'
cfg['rpc-enabled'] = True
cfg['rpc-port'] = 9091
cfg['download-dir'] = dl_dir
cfg['incomplete-dir-enabled'] = True
cfg['incomplete-dir'] = inc_dir
cfg['umask'] = 0
with open(path, 'w') as f:
    json.dump(cfg, f, indent=2)
EOF

chown debian-transmission:debian-transmission "$CONFIG_FILE"
chmod 644 "$CONFIG_FILE"

# AppArmor override
if [ -d /etc/apparmor.d/local ]; then
    cat > /etc/apparmor.d/local/transmission-daemon <<EOF
owner $DOWNLOAD_DIR/ rw,
owner $DOWNLOAD_DIR/** rw,
EOF
    systemctl reload apparmor 2>/dev/null || true
fi

systemctl enable transmission-daemon
systemctl start transmission-daemon

# ============================================================
# PART 2: Flask App Creation
# ============================================================

APP_DIR="/opt/transmission-dashboard"
echo "=== [3/6] Creating Flask app at $APP_DIR ==="
mkdir -p "$APP_DIR/templates" "$APP_DIR/static"

# --- app.py ---
cat > "$APP_DIR/app.py" <<'PYEOF'
import os
import json
import sqlite3
import subprocess
import urllib.request
import urllib.parse
from datetime import datetime
from functools import wraps
from flask import Flask, render_template, request, jsonify, redirect, url_for, session, send_file, abort

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

# Configuration
DOWNLOAD_DIR = os.environ.get("DOWNLOAD_DIR", os.path.expanduser("~/Downloads"))
DB_PATH = os.path.join(os.path.dirname(__file__), "dashboard.db")
MAX_DOWNLOAD_SIZE_GB = 30
TRANSMISSION_RPC = "http://localhost:9091/transmission/rpc"

# Default login credentials (change via env or edit)
DEFAULT_USER = os.environ.get("DASH_USER", "admin")
DEFAULT_PASS = os.environ.get("DASH_PASS", "admin123")

# --- Database helpers ---
def get_db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn

def init_db():
    conn = get_db()
    conn.execute("""
        CREATE TABLE IF NOT EXISTS torrents (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            unique_key TEXT UNIQUE NOT NULL,
            magnet TEXT NOT NULL,
            name TEXT,
            size_bytes INTEGER DEFAULT 0,
            added_at TEXT,
            transmission_id INTEGER
        )
    """)
    conn.commit()
    conn.close()

init_db()

# --- Auth helpers ---
def login_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        if not session.get("logged_in"):
            return redirect(url_for("login"))
        return f(*args, **kwargs)
    return decorated

@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        u = request.form.get("username", "")
        p = request.form.get("password", "")
        if u == DEFAULT_USER and p == DEFAULT_PASS:
            session["logged_in"] = True
            return redirect(url_for("dashboard"))
        return render_template("login.html", error="Invalid credentials")
    return render_template("login.html", error=None)

@app.route("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))

# --- Transmission RPC helpers ---
def transmission_request(method, arguments=None):
    """Make a request to Transmission RPC without auth."""
    payload = {"method": method, "arguments": arguments or {}}
    data = json.dumps(payload).encode()
    req = urllib.request.Request(TRANSMISSION_RPC, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            # Transmission returns 409 with X-Transmission-Session-Id first time
            if resp.status == 409:
                session_id = resp.headers.get("X-Transmission-Session-Id", "")
                req.add_header("X-Transmission-Session-Id", session_id)
                with urllib.request.urlopen(req, timeout=10) as resp2:
                    return json.loads(resp2.read().decode())
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        if e.code == 409:
            session_id = e.headers.get("X-Transmission-Session-Id", "")
            req.add_header("X-Transmission-Session-Id", session_id)
            with urllib.request.urlopen(req, timeout=10) as resp2:
                return json.loads(resp2.read().decode())
        raise

def get_torrents():
    try:
        result = transmission_request("torrent-get", {
            "fields": ["id", "name", "percentDone", "rateDownload", "totalSize", "status"]
        })
        return result.get("arguments", {}).get("torrents", [])
    except Exception:
        return []

def add_torrent_to_transmission(magnet):
    try:
        result = transmission_request("torrent-add", {"filename": magnet})
        return result.get("arguments", {}).get("torrent-added", {})
    except Exception:
        return None

def remove_torrent_from_transmission(tid, delete_local=False):
    try:
        transmission_request("torrent-remove", {"ids": [tid], "delete-local-data": delete_local})
        return True
    except Exception:
        return False

# --- Weather helper (Hyderabad) ---
def get_hyderabad_weather():
    """Fetch Hyderabad weather from Open-Meteo (no API key needed)."""
    # Hyderabad coordinates: 17.3850, 78.4867
    url = (
        "https://api.open-meteo.com/v1/forecast?"
        "latitude=17.3850&longitude=78.4867"
        "&current=temperature_2m,relative_humidity_2m,wind_speed_10m,weather_code"
        "&timezone=Asia/Kolkata"
    )
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = json.loads(resp.read().decode())
            current = data.get("current", {})
            return {
                "city": "Hyderabad",
                "temperature": current.get("temperature_2m"),
                "humidity": current.get("relative_humidity_2m"),
                "wind_speed": current.get("wind_speed_10m"),
                "weather_code": current.get("weather_code"),
                "time": current.get("time"),
            }
    except Exception as e:
        return {"city": "Hyderabad", "error": str(e)}

# --- Routes ---
@app.route("/health")
def health():
    weather = get_hyderabad_weather()
    return jsonify({
        "status": "healthy",
        "timestamp": datetime.now().isoformat(),
        "weather": weather,
    })

@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html")

@app.route("/api/torrents", methods=["GET"])
@login_required
def api_torrents():
    """Return torrents from Transmission merged with DB entries."""
    transmission_torrents = get_torrents()
    conn = get_db()
    db_entries = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()

    # Build lookup by transmission id
    t_by_id = {t["id"]: t for t in transmission_torrents}
    result = []
    for row in db_entries:
        tid = row["transmission_id"]
        t = t_by_id.get(tid, {})
        result.append({
            "id": row["id"],
            "unique_key": row["unique_key"],
            "magnet": row["magnet"],
            "name": t.get("name", row["name"] or "Unknown"),
            "size_bytes": t.get("totalSize", row["size_bytes"] or 0),
            "percent_done": t.get("percentDone", 0),
            "download_speed_bps": t.get("rateDownload", 0),
            "status": t.get("status", -1),
            "added_at": row["added_at"],
        })
    return jsonify(result)

@app.route("/api/torrents/add", methods=["POST"])
@login_required
def api_add_torrent():
    data = request.get_json()
    magnet = data.get("magnet", "").strip()
    if not magnet:
        return jsonify({"error": "Magnet link required"}), 400

    # Check folder size limit
    total_size = get_folder_size(DOWNLOAD_DIR)
    if total_size >= MAX_DOWNLOAD_SIZE_GB * 1024 * 1024 * 1024:
        return jsonify({
            "error": f"Downloads folder exceeds {MAX_DOWNLOAD_SIZE_GB}GB. Delete some files first."
        }), 400

    # Generate unique key from magnet
    unique_key = str(abs(hash(magnet)) % (10**12))

    # Add to Transmission
    added = add_torrent_to_transmission(magnet)
    transmission_id = added.get("id") if added else None
    name = added.get("name", "Unknown") if added else "Unknown"

    # Store in DB
    conn = get_db()
    try:
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id) VALUES (?, ?, ?, ?, ?)",
            (unique_key, magnet, name, datetime.now().isoformat(), transmission_id)
        )
        conn.commit()
    except sqlite3.IntegrityError:
        conn.close()
        return jsonify({"error": "Torrent already exists"}), 400
    conn.close()

    return jsonify({"success": True, "unique_key": unique_key, "name": name})

@app.route("/api/torrents/<int:entry_id>", methods=["DELETE"])
@login_required
def api_delete_torrent(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id = ?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404

    if row["transmission_id"]:
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)

    conn.execute("DELETE FROM torrents WHERE id = ?", (entry_id,))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/torrents/resubmit", methods=["POST"])
@login_required
def api_resubmit_torrent():
    data = request.get_json()
    magnet = data.get("magnet", "").strip()
    if not magnet:
        return jsonify({"error": "Magnet required"}), 400

    added = add_torrent_to_transmission(magnet)
    if not added:
        return jsonify({"error": "Failed to add torrent"}), 500

    unique_key = str(abs(hash(magnet)) % (10**12))
    conn = get_db()
    conn.execute(
        "INSERT OR REPLACE INTO torrents (unique_key, magnet, name, added_at, transmission_id) VALUES (?, ?, ?, ?, ?)",
        (unique_key, magnet, added.get("name", "Unknown"), datetime.now().isoformat(), added.get("id"))
    )
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/files", methods=["GET"])
@login_required
def api_files():
    """List files in Downloads folder."""
    files = []
    if os.path.isdir(DOWNLOAD_DIR):
        for root, dirs, filenames in os.walk(DOWNLOAD_DIR):
            for fn in filenames:
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, DOWNLOAD_DIR)
                try:
                    st = os.stat(full)
                    files.append({
                        "name": rel,
                        "size": st.st_size,
                        "mtime": datetime.fromtimestamp(st.st_mtime).isoformat(),
                    })
                except OSError:
                    pass
    files.sort(key=lambda x: x["mtime"], reverse=True)
    total = get_folder_size(DOWNLOAD_DIR)
    return jsonify({
        "files": files,
        "total_size_gb": round(total / (1024**3), 2),
        "limit_gb": MAX_DOWNLOAD_SIZE_GB,
    })

@app.route("/api/files/delete", methods=["POST"])
@login_required
def api_delete_file():
    data = request.get_json()
    rel_path = data.get("path", "")
    if not rel_path:
        return jsonify({"error": "Path required"}), 400

    # Security: prevent path traversal
    full = os.path.abspath(os.path.join(DOWNLOAD_DIR, rel_path))
    if not full.startswith(os.path.abspath(DOWNLOAD_DIR)):
        return jsonify({"error": "Invalid path"}), 400
    if not os.path.isfile(full):
        return jsonify({"error": "File not found"}), 404

    try:
        os.remove(full)
        return jsonify({"success": True})
    except OSError as e:
        return jsonify({"error": str(e)}), 500

@app.route("/play/<path:filename>")
@login_required
def play_video(filename):
    """Render a page with video tag for the given file."""
    full = os.path.abspath(os.path.join(DOWNLOAD_DIR, filename))
    if not full.startswith(os.path.abspath(DOWNLOAD_DIR)):
        abort(400)
    if not os.path.isfile(full):
        abort(404)
    return render_template("play.html", filename=filename)

@app.route("/stream/<path:filename>")
@login_required
def stream_video(filename):
    """Stream video file with Range support."""
    full = os.path.abspath(os.path.join(DOWNLOAD_DIR, filename))
    if not full.startswith(os.path.abspath(DOWNLOAD_DIR)):
        abort(400)
    if not os.path.isfile(full):
        abort(404)
    return send_file(full, mimetype="video/mp4", conditional=True)

def get_folder_size(path):
    total = 0
    if os.path.isdir(path):
        for root, dirs, files in os.walk(path):
            for f in files:
                try:
                    total += os.path.getsize(os.path.join(root, f))
                except OSError:
                    pass
    return total

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# --- templates/login.html ---
cat > "$APP_DIR/templates/login.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head><title>Login</title></head>
<body>
<h2>Login</h2>
{% if error %}<p style="color:red">{{ error }}</p>{% endif %}
<form method="post">
    <label>Username: <input name="username" required></label><br>
    <label>Password: <input name="password" type="password" required></label><br>
    <button type="submit">Login</button>
</form>
</body>
</html>
HTMLEOF

# --- templates/dashboard.html ---
cat > "$APP_DIR/templates/dashboard.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
    <title>Transmission Dashboard</title>
    <style>
        body { font-family: sans-serif; max-width: 1200px; margin: 20px auto; padding: 0 16px; }
        table { width: 100%; border-collapse: collapse; margin: 12px 0; }
        th, td { border: 1px solid #ccc; padding: 6px 8px; text-align: left; font-size: 14px; }
        th { background: #f4f4f4; }
        .bar { background: #ddd; height: 16px; border-radius: 4px; overflow: hidden; }
        .bar-fill { background: #4caf50; height: 100%; }
        input[type=text] { width: 70%; padding: 6px; }
        button { padding: 6px 12px; cursor: pointer; }
        .danger { color: #c00; }
        .small { font-size: 12px; color: #666; }
    </style>
</head>
<body>
<h1>Transmission Dashboard</h1>
<p><a href="/logout">Logout</a> | <a href="/health">Health JSON</a></p>

<h2>Add Torrent</h2>
<input type="text" id="magnet" placeholder="magnet:?xt=urn:btih:...">
<button onclick="addTorrent()">Add</button>
<p id="addMsg" class="small"></p>

<h2>Torrents</h2>
<table id="torrentTable">
    <thead>
        <tr><th>Key</th><th>Name</th><th>Size</th><th>Speed (MB/s)</th><th>Progress</th><th>Date</th><th>Actions</th></tr>
    </thead>
    <tbody></tbody>
</table>

<h2>Downloaded Files <span id="sizeInfo" class="small"></span></h2>
<table id="fileTable">
    <thead><tr><th>Name</th><th>Size</th><th>Date</th><th>Actions</th></tr></thead>
    <tbody></tbody>
</table>

<script>
async function api(url, opts={}) {
    const r = await fetch(url, opts);
    return r.json();
}

async function loadTorrents() {
    const data = await api('/api/torrents');
    const tbody = document.querySelector('#torrentTable tbody');
    tbody.innerHTML = '';
    data.forEach(t => {
        const sizeGB = (t.size_bytes / (1024**3)).toFixed(2);
        const speedMB = (t.download_speed_bps / (1024**2)).toFixed(2);
        const pct = (t.percent_done * 100).toFixed(1);
        const tr = document.createElement('tr');
        tr.innerHTML = `
            <td><code>${t.unique_key}</code></td>
            <td>${t.name}</td>
            <td>${sizeGB} GB</td>
            <td>${speedMB}</td>
            <td><div class="bar"><div class="bar-fill" style="width:${pct}%"></div></div>${pct}%</td>
            <td>${t.added_at ? t.added_at.slice(0,19) : ''}</td>
            <td>
                <button onclick="deleteTorrent(${t.id})">Delete</button>
                <button onclick="resubmit('${t.magnet.replace(/'/g,"\\'")}')">Resubmit</button>
            </td>
        `;
        tbody.appendChild(tr);
    });
}

async function loadFiles() {
    const data = await api('/api/files');
    document.getElementById('sizeInfo').textContent = 
        `(${data.total_size_gb} GB / ${data.limit_gb} GB limit)`;
    const tbody = document.querySelector('#fileTable tbody');
    tbody.innerHTML = '';
    data.files.forEach(f => {
        const sizeMB = (f.size / (1024**2)).toFixed(2);
        const tr = document.createElement('tr');
        tr.innerHTML = `
            <td>${f.name}</td>
            <td>${sizeMB} MB</td>
            <td>${f.mtime.slice(0,19)}</td>
            <td>
                <button onclick="window.open('/play/${encodeURIComponent(f.name)}','_blank')">Play</button>
                <button class="danger" onclick="deleteFile('${f.name.replace(/'/g,"\\'")}')">Delete</button>
            </td>
        `;
        tbody.appendChild(tr);
    });
}

async function addTorrent() {
    const magnet = document.getElementById('magnet').value.trim();
    if (!magnet) return;
    const res = await api('/api/torrents/add', {
        method: 'POST',
        headers: {'Content-Type':'application/json'},
        body: JSON.stringify({magnet})
    });
    document.getElementById('addMsg').textContent = res.error || 'Added! Key: ' + res.unique_key;
    if (!res.error) document.getElementById('magnet').value = '';
    loadTorrents();
    loadFiles();
}

async function deleteTorrent(id) {
    if (!confirm('Delete this torrent entry?')) return;
    await api('/api/torrents/' + id, {method:'DELETE'});
    loadTorrents();
}

async function resubmit(magnet) {
    const res = await api('/api/torrents/resubmit', {
        method:'POST',
        headers:{'Content-Type':'application/json'},
        body: JSON.stringify({magnet})
    });
    alert(res.error || 'Resubmitted');
    loadTorrents();
}

async function deleteFile(path) {
    if (!confirm('Delete file ' + path + '?')) return;
    const res = await api('/api/files/delete', {
        method:'POST',
        headers:{'Content-Type':'application/json'},
        body: JSON.stringify({path})
    });
    if (res.error) alert(res.error);
    loadFiles();
}

loadTorrents();
loadFiles();
setInterval(loadTorrents, 5000);
setInterval(loadFiles, 10000);
</script>
</body>
</html>
HTMLEOF

# --- templates/play.html ---
cat > "$APP_DIR/templates/play.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head><title>Play {{ filename }}</title></head>
<body style="background:#000; color:#fff; margin:0; padding:20px;">
<h3>{{ filename }}</h3>
<video controls autoplay style="width:100%; max-height:90vh;">
    <source src="/stream/{{ filename }}" type="video/mp4">
    Your browser does not support video.
</video>
<p><a href="/" style="color:#8cf;">Back to Dashboard</a></p>
</body>
</html>
HTMLEOF

# --- requirements.txt ---
cat > "$APP_DIR/requirements.txt" <<'REQEOF'
flask
REQEOF

# Create venv and install Flask
echo "=== [4/6] Installing Flask in venv ==="
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet flask

# Create systemd service for Flask
cat > /etc/systemd/system/transmission-dashboard.service <<EOF
[Unit]
Description=Transmission Dashboard Flask App
After=network.target transmission-daemon.service

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
Environment="DOWNLOAD_DIR=$DOWNLOAD_DIR"
Environment="DASH_USER=admin"
Environment="DASH_PASS=admin123"
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/app.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable transmission-dashboard
systemctl start transmission-dashboard

# ============================================================
# PART 3: Cloudflare Tunnel (http2)
# ============================================================

echo "=== [5/6] Setting up Cloudflare Tunnel (http2) ==="

# Install cloudflared if not present
if ! command -v cloudflared &>/dev/null; then
    curl -fsSL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb -o /tmp/cloudflared.deb
    dpkg -i /tmp/cloudflared.deb
    rm -f /tmp/cloudflared.deb
fi

# Start tunnel in background with http2 protocol
# Using nohup so it persists; for production use systemd unit
nohup cloudflared tunnel --url http://localhost:5000 --protocol http2 > /tmp/cloudflared.log 2>&1 &

echo "=== [6/6] Waiting for tunnel URL ==="
sleep 5
TUNNEL_URL=$(grep -oP 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' /tmp/cloudflared.log | head -1)

echo ""
echo "========================================="
echo "SETUP COMPLETE"
echo "========================================="
echo ""
echo "Local Dashboard:  http://localhost:5000"
echo "Health Check:     http://localhost:5000/health"
echo "Login:            admin / admin123"
echo ""
if [ -n "$TUNNEL_URL" ]; then
    echo "Public URL:       $TUNNEL_URL"
    echo "Health (public):  $TUNNEL_URL/health"
else
    echo "Tunnel URL not detected yet. Check: tail -f /tmp/cloudflared.log"
fi
echo ""
echo "Download directory: $DOWNLOAD_DIR"
echo "Transmission RPC:   http://localhost:9091"
echo ""
echo "To stop everything:"
echo "  sudo systemctl stop transmission-dashboard transmission-daemon"
echo "  pkill -f 'cloudflared tunnel'"
echo ""
echo "To view tunnel log: tail -f /tmp/cloudflared.log"
