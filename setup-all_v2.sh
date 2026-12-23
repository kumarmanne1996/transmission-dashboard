#!/bin/bash
set -e

# ============================================================
# PART 1: Transmission Setup
# ============================================================

USER_HOME="/home/kumar"
DOWNLOAD_DIR="/home/kumar/Downloads/torrent_downloads"
INCOMPLETE_DIR="/home/kumar/Downloads/torrent_incomplete"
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

chmod 755 "$USER_HOME"
mkdir -p "$DOWNLOAD_DIR" "$INCOMPLETE_DIR"

chown -R debian-transmission:debian-transmission "$DOWNLOAD_DIR"
chown -R debian-transmission:debian-transmission "$INCOMPLETE_DIR"
find "$DOWNLOAD_DIR" -type d -exec chmod 775 {} \; 2>/dev/null || true
find "$DOWNLOAD_DIR" -type f -exec chmod 664 {} \; 2>/dev/null || true
chmod g+s "$DOWNLOAD_DIR"

# Fix stale resume files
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

if [ -d /etc/apparmor.d/local ]; then
    cat > /etc/apparmor.d/local/transmission-daemon <<EOF
owner $DOWNLOAD_DIR/ rw,
owner $DOWNLOAD_DIR/** rw,
owner $INCOMPLETE_DIR/ rw,
owner $INCOMPLETE_DIR/** rw,
EOF
    systemctl reload apparmor 2>/dev/null || true
fi

systemctl enable transmission-daemon
systemctl start transmission-daemon

# ============================================================
# PART 2: Flask App
# ============================================================

APP_DIR="/opt/transmission-dashboard"
echo "=== [3/6] Creating Flask app at $APP_DIR ==="
mkdir -p "$APP_DIR/templates" "$APP_DIR/static"
rm -f "$APP_DIR/dashboard.db"

# --- app.py ---
cat > "$APP_DIR/app.py" <<'PYEOF'
import os
import json
import sqlite3
import time
import threading
import urllib.request
import urllib.error
from datetime import datetime
from functools import wraps
from flask import Flask, render_template, request, jsonify, redirect, url_for, session, send_file, abort

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = "/home/kumar/Downloads/torrent_downloads"
DB_PATH = os.path.join(os.path.dirname(__file__), "dashboard.db")
MAX_DOWNLOAD_SIZE_GB = 30
TRANSMISSION_RPC = "http://localhost:9091/transmission/rpc"
DEFAULT_USER = os.environ.get("DASH_USER", "admin")
DEFAULT_PASS = os.environ.get("DASH_PASS", "admin123")
PER_PAGE = 50
VIDEO_EXTS = ('.mp4', '.mkv')
CLEANUP_AGE_SECONDS = 300  # only delete non-video files older than 5 min

# --- DB ---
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
            file_path TEXT,
            size_bytes INTEGER DEFAULT 0,
            added_at TEXT,
            transmission_id INTEGER,
            file_deleted INTEGER DEFAULT 0,
            torrent_removed INTEGER DEFAULT 0
        )
    """)
    conn.commit()
    conn.close()

init_db()

# --- Auth ---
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

# --- Transmission RPC ---
def transmission_request(method, arguments=None):
    payload = {"method": method, "arguments": arguments or {}}
    data = json.dumps(payload).encode()
    req = urllib.request.Request(TRANSMISSION_RPC, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        if e.code == 409:
            sid = e.headers.get("X-Transmission-Session-Id", "")
            req.add_header("X-Transmission-Session-Id", sid)
            with urllib.request.urlopen(req, timeout=10) as resp2:
                return json.loads(resp2.read().decode())
        raise

def get_torrents():
    try:
        result = transmission_request("torrent-get", {
            "fields": ["id", "name", "percentDone", "rateDownload",
                       "totalSize", "status", "downloadDir"]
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

def stop_torrent(tid):
    try:
        transmission_request("torrent-stop", {"ids": [tid]})
        return True
    except Exception:
        return False

def start_torrent(tid):
    try:
        transmission_request("torrent-start", {"ids": [tid]})
        return True
    except Exception:
        return False

# --- File helpers ---
def scan_video_files():
    """Walk DOWNLOAD_DIR once, return dict {rel_path: size} for .mp4/.mkv files."""
    result = {}
    if not os.path.isdir(DOWNLOAD_DIR):
        return result
    for root, dirs, files in os.walk(DOWNLOAD_DIR):
        for f in files:
            if f.lower().endswith(VIDEO_EXTS):
                full = os.path.join(root, f)
                try:
                    result[os.path.relpath(full, DOWNLOAD_DIR)] = os.path.getsize(full)
                except OSError:
                    pass
    return result

def match_video_for_torrent(torrent_name, video_map):
    """Find best matching video file for a torrent name."""
    if not torrent_name:
        return None
    nl = torrent_name.lower()
    for rel in video_map:
        if nl in rel.lower():
            return rel
    return None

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

# --- Cleanup thread: delete non-video files ---
def cleanup_worker():
    while True:
        try:
            now = time.time()
            for root, dirs, files in os.walk(DOWNLOAD_DIR):
                if '.incomplete' in root.split(os.sep):
                    continue
                for f in files:
                    if f.lower().endswith(VIDEO_EXTS):
                        continue
                    full = os.path.join(root, f)
                    try:
                        if now - os.path.getmtime(full) > CLEANUP_AGE_SECONDS:
                            os.remove(full)
                            print(f"[cleanup] removed {full}", flush=True)
                    except OSError:
                        pass
                try:
                    if root != DOWNLOAD_DIR and not os.listdir(root):
                        os.rmdir(root)
                        print(f"[cleanup] removed empty dir {root}", flush=True)
                except OSError:
                    pass
        except Exception as e:
            print(f"[cleanup] error: {e}", flush=True)
        time.sleep(60)

threading.Thread(target=cleanup_worker, daemon=True).start()

# --- Weather ---
def get_hyderabad_weather():
    url = ("https://api.open-meteo.com/v1/forecast?"
           "latitude=17.3850&longitude=78.4867"
           "&current=temperature_2m,relative_humidity_2m,wind_speed_10m,weather_code"
           "&timezone=Asia/Kolkata")
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = json.loads(resp.read().decode())
            c = data.get("current", {})
            return {"city": "Hyderabad", "temperature": c.get("temperature_2m"),
                    "humidity": c.get("relative_humidity_2m"),
                    "wind_speed": c.get("wind_speed_10m"),
                    "weather_code": c.get("weather_code"),
                    "time": c.get("time")}
    except Exception as e:
        return {"city": "Hyderabad", "error": str(e)}

# --- Routes ---
@app.route("/health")
def health():
    return jsonify({"status": "healthy",
                    "timestamp": datetime.now().isoformat(),
                    "weather": get_hyderabad_weather()})

@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html")

@app.route("/api/torrents", methods=["GET"])
@login_required
def api_torrents():
    page = max(1, int(request.args.get("page", 1)))
    search = request.args.get("search", "").strip().lower()

    t_list = get_torrents()
    t_by_id = {t["id"]: t for t in t_list}
    video_map = scan_video_files()

    conn = get_db()
    rows = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()

    out = []
    for row in rows:
        tid = row["transmission_id"]
        t = t_by_id.get(tid)
        torrent_exists = t is not None

        # Torrent state
        if not torrent_exists:
            t_state = "Removed"
            percent = 100 if row["file_path"] else 0
            speed = 0
            size = row["size_bytes"] or 0
            paused = False
        else:
            paused = (t.get("status") == 0)
            percent = t.get("percentDone", 0) * 100
            speed = t.get("rateDownload", 0)
            size = t.get("totalSize", 0) or row["size_bytes"] or 0
            if paused:
                t_state = "Paused"
            elif percent >= 100:
                t_state = "Complete"
            else:
                t_state = "Active"

        # File state
        file_path = row["file_path"]
        if not file_path and t:
            file_path = match_video_for_torrent(t.get("name"), video_map)

        file_exists = False
        if file_path:
            full = os.path.join(DOWNLOAD_DIR, file_path)
            file_exists = os.path.isfile(full)

        if file_exists:
            f_state = "Present"
        elif row["file_deleted"] == 1 or (file_path and not file_exists):
            f_state = "Deleted"
        elif not file_path and not torrent_exists:
            f_state = "Missing"
        elif percent >= 100 and not file_exists:
            f_state = "Missing"
        else:
            f_state = "Pending"

        # Search filter
        searchable = f"{row['unique_key']} {row['name'] or ''} {row['magnet']}".lower()
        if search and search not in searchable:
            continue

        # Save discovered file path back to DB
        if file_path and file_path != row["file_path"]:
            conn = get_db()
            conn.execute("UPDATE torrents SET file_path=?, size_bytes=? WHERE id=?",
                         (file_path, size, row["id"]))
            conn.commit()
            conn.close()

        out.append({
            "id": row["id"],
            "unique_key": row["unique_key"],
            "magnet": row["magnet"],
            "name": t["name"] if t else (row["name"] or "Unknown"),
            "size_bytes": size,
            "percent_done": percent,
            "download_speed_bps": speed,
            "added_at": row["added_at"],
            "file_path": file_path,
            "file_exists": file_exists,
            "torrent_state": t_state,
            "file_state": f_state,
            "in_transmission": torrent_exists,
            "paused": paused,
            "can_resubmit": (t_state == "Removed" or f_state == "Deleted" or f_state == "Missing"),
        })

    total = len(out)
    total_pages = max(1, (total + PER_PAGE - 1) // PER_PAGE)
    page = min(page, total_pages)
    start = (page - 1) * PER_PAGE
    paginated = out[start:start + PER_PAGE]

    return jsonify({
        "torrents": paginated,
        "page": page,
        "per_page": PER_PAGE,
        "total": total,
        "total_pages": total_pages,
    })

@app.route("/api/torrents/add", methods=["POST"])
@login_required
def api_add_torrent():
    data = request.get_json() or {}
    magnet = data.get("magnet", "").strip()
    if not magnet:
        return jsonify({"error": "Magnet link required"}), 400

    total_size = get_folder_size(DOWNLOAD_DIR)
    if total_size >= MAX_DOWNLOAD_SIZE_GB * 1024 * 1024 * 1024:
        return jsonify({"error": f"Downloads folder exceeds {MAX_DOWNLOAD_SIZE_GB}GB. Delete files first."}), 400

    unique_key = str(abs(hash(magnet)) % (10**12))
    added = add_torrent_to_transmission(magnet)
    transmission_id = added.get("id") if added else None
    name = added.get("name", "Unknown") if added else "Unknown"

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

@app.route("/api/torrents/<int:entry_id>/pause", methods=["POST"])
@login_required
def api_pause(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    ok = stop_torrent(row["transmission_id"])
    return jsonify({"success": ok})

@app.route("/api/torrents/<int:entry_id>/resume", methods=["POST"])
@login_required
def api_resume(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    ok = start_torrent(row["transmission_id"])
    return jsonify({"success": ok})

@app.route("/api/torrents/<int:entry_id>/remove", methods=["DELETE"])
@login_required
def api_delete_torrent(entry_id):
    """Delete torrent from Transmission only, keep file on disk."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    if row["transmission_id"]:
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
    conn.execute("UPDATE torrents SET torrent_removed=1 WHERE id=?", (entry_id,))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/torrents/<int:entry_id>/resubmit", methods=["POST"])
@login_required
def api_resubmit(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row:
        return jsonify({"error": "Not found"}), 404

    added = add_torrent_to_transmission(row["magnet"])
    if not added:
        return jsonify({"error": "Failed to add torrent"}), 500

    conn = get_db()
    conn.execute(
        "UPDATE torrents SET transmission_id=?, torrent_removed=0, file_deleted=0, file_path=NULL, name=? WHERE id=?",
        (added.get("id"), added.get("name", row["name"]), entry_id)
    )
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/files", methods=["GET"])
@login_required
def api_files():
    files = []
    if os.path.isdir(DOWNLOAD_DIR):
        for root, dirs, fnames in os.walk(DOWNLOAD_DIR):
            for fn in fnames:
                if not fn.lower().endswith(VIDEO_EXTS):
                    continue
                full = os.path.join(root, fn)
                try:
                    st = os.stat(full)
                    files.append({
                        "name": os.path.relpath(full, DOWNLOAD_DIR),
                        "size": st.st_size,
                        "mtime": datetime.fromtimestamp(st.st_mtime).isoformat(),
                    })
                except OSError:
                    pass
    files.sort(key=lambda x: x["mtime"], reverse=True)
    total = get_folder_size(DOWNLOAD_DIR)
    return jsonify({"files": files,
                    "total_size_gb": round(total / (1024**3), 2),
                    "limit_gb": MAX_DOWNLOAD_SIZE_GB})

@app.route("/api/torrents/<int:entry_id>/delete-file", methods=["POST"])
@login_required
def api_delete_file_for_torrent(entry_id):
    """Delete the video file for a torrent AND remove torrent from Transmission."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row:
        return jsonify({"error": "Not found"}), 404

    video_map = scan_video_files()
    file_path = row["file_path"]
    if not file_path or file_path not in video_map:
        # try to find by name
        t_list = get_torrents()
        t_by_id = {t["id"]: t for t in t_list}
        t = t_by_id.get(row["transmission_id"])
        fname = t["name"] if t else row["name"]
        file_path = match_video_for_torrent(fname, video_map)

    if file_path:
        full = os.path.join(DOWNLOAD_DIR, file_path)
        if os.path.isfile(full):
            try:
                os.remove(full)
            except OSError as e:
                return jsonify({"error": str(e)}), 500
            # remove empty parent dir
            parent = os.path.dirname(full)
            if parent != DOWNLOAD_DIR:
                try:
                    if not os.listdir(parent):
                        os.rmdir(parent)
                except OSError:
                    pass

    # Also stop/remove torrent to prevent redownload
    if row["transmission_id"]:
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)

    conn = get_db()
    conn.execute("UPDATE torrents SET file_deleted=1, torrent_removed=1, file_path=NULL WHERE id=?",
                 (entry_id,))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/play/<path:filename>")
@login_required
def play_video(filename):
    full = os.path.abspath(os.path.join(DOWNLOAD_DIR, filename))
    if not full.startswith(os.path.abspath(DOWNLOAD_DIR)):
        abort(400)
    if not os.path.isfile(full):
        abort(404)
    return render_template("play.html", filename=filename)

@app.route("/stream/<path:filename>")
@login_required
def stream_video(filename):
    full = os.path.abspath(os.path.join(DOWNLOAD_DIR, filename))
    if not full.startswith(os.path.abspath(DOWNLOAD_DIR)):
        abort(400)
    if not os.path.isfile(full):
        abort(404)
    return send_file(full, mimetype="video/mp4", conditional=True)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# --- templates/login.html ---
cat > "$APP_DIR/templates/login.html" <<'HTMLEOF'
<!DOCTYPE html>
<html><head><title>Login</title></head>
<body>
<h2>Login</h2>
{% if error %}<p style="color:red">{{ error }}</p>{% endif %}
<form method="post">
  <label>Username: <input name="username" required></label><br>
  <label>Password: <input name="password" type="password" required></label><br>
  <button type="submit">Login</button>
</form>
</body></html>
HTMLEOF

# --- templates/dashboard.html ---
cat > "$APP_DIR/templates/dashboard.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<title>Transmission Dashboard</title>
<style>
  body { font-family: sans-serif; max-width: 1400px; margin: 20px auto; padding: 0 16px; }
  table { width: 100%; border-collapse: collapse; margin: 12px 0; }
  th, td { border: 1px solid #ccc; padding: 6px 8px; text-align: left; font-size: 13px; }
  th { background: #f4f4f4; }
  .bar { background: #ddd; height: 14px; border-radius: 4px; overflow: hidden; min-width: 80px; }
  .bar-fill { background: #4caf50; height: 100%; }
  .active { color: #0a0; font-weight: bold; }
  .paused { color: #b80; font-weight: bold; }
  .removed { color: #c00; font-weight: bold; }
  .complete { color: #06c; font-weight: bold; }
  .present { color: #0a0; }
  .deleted { color: #c00; font-weight: bold; }
  .pending { color: #888; }
  input[type=text] { width: 60%; padding: 6px; }
  button { padding: 4px 8px; cursor: pointer; margin: 1px; font-size: 12px; }
  .danger { color: #c00; }
  .pagination { margin: 12px 0; }
  .pagination button { padding: 6px 10px; margin: 0 2px; }
  .pagination .current { background: #06c; color: #fff; }
  code { background: #f4f4f4; padding: 1px 4px; border-radius: 3px; font-size: 11px; }
</style>
</head>
<body>
<h1>Transmission Dashboard</h1>
<p><a href="/logout">Logout</a> | <a href="/health">Health JSON</a></p>

<h2>Add Torrent</h2>
<input type="text" id="magnet" placeholder="magnet:?xt=urn:btih:...">
<button onclick="addTorrent()">Add</button>
<p id="addMsg" style="font-size:12px;color:#666"></p>

<h2>Torrents</h2>
<div style="margin-bottom:8px">
  <input type="text" id="search" placeholder="Search name / key / magnet..." oninput="onSearch()">
</div>

<table>
  <thead>
    <tr>
      <th>Key</th>
      <th>Name</th>
      <th>Size</th>
      <th>Speed (MB/s)</th>
      <th>Progress</th>
      <th>Added</th>
      <th>Torrent Status</th>
      <th>File Status</th>
      <th>Actions</th>
    </tr>
  </thead>
  <tbody id="torrentBody"></tbody>
</table>

<div class="pagination" id="pagination"></div>

<script>
let currentPage = 1;
let searchTimer = null;

async function api(url, opts={}) {
  const r = await fetch(url, opts);
  return r.json();
}

function stateClass(s) {
  return s.toLowerCase();
}

async function loadTorrents() {
  const search = document.getElementById('search').value.trim();
  const url = `/api/torrents?page=${currentPage}&search=${encodeURIComponent(search)}`;
  const data = await api(url);
  const tbody = document.getElementById('torrentBody');
  tbody.innerHTML = '';

  data.torrents.forEach(t => {
    const sizeGB = (t.size_bytes / (1024**3)).toFixed(2);
    const speedMB = (t.download_speed_bps / (1024**2)).toFixed(2);
    const pct = t.percent_done.toFixed(1);
    const date = t.added_at ? t.added_at.slice(0,19).replace('T',' ') : '';

    // Build action buttons
    let actions = '';
    if (t.file_exists && t.file_path) {
      actions += `<button onclick="window.open('/play/${encodeURIComponent(t.file_path)}','_blank')">Play</button>`;
    }
    if (t.in_transmission) {
      if (t.paused) {
        actions += `<button onclick="resumeTorrent(${t.id})">Resume</button>`;
      } else {
        actions += `<button onclick="pauseTorrent(${t.id})">Pause</button>`;
      }
      actions += `<button class="danger" onclick="removeTorrent(${t.id})">Delete Torrent</button>`;
    }
    if (t.file_exists) {
      actions += `<button class="danger" onclick="deleteFile(${t.id})">Delete File</button>`;
    }
    if (t.can_resubmit) {
      actions += `<button onclick="resubmit(${t.id})">Resubmit</button>`;
    }

    const tr = document.createElement('tr');
    tr.innerHTML = `
      <td><code>${t.unique_key}</code></td>
      <td>${escapeHtml(t.name)}</td>
      <td>${sizeGB} GB</td>
      <td>${speedMB}</td>
      <td><div class="bar"><div class="bar-fill" style="width:${pct}%"></div></div>${pct}%</td>
      <td>${date}</td>
      <td class="${stateClass(t.torrent_state)}">${t.torrent_state}</td>
      <td class="${stateClass(t.file_state)}">${t.file_state}</td>
      <td>${actions || '<span style="color:#999">—</span>'}</td>
    `;
    tbody.appendChild(tr);
  });

  renderPagination(data.page, data.total_pages, data.total);
}

function renderPagination(page, totalPages, total) {
  const el = document.getElementById('pagination');
  let html = `<span style="margin-right:8px;color:#666">${total} total — Page ${page} of ${totalPages}</span>`;
  html += `<button ${page<=1?'disabled':''} onclick="gotoPage(${page-1})">&laquo; Prev</button>`;
  for (let i = Math.max(1, page-2); i <= Math.min(totalPages, page+2); i++) {
    html += `<button class="${i===page?'current':''}" onclick="gotoPage(${i})">${i}</button>`;
  }
  html += `<button ${page>=totalPages?'disabled':''} onclick="gotoPage(${page+1})">Next &raquo;</button>`;
  el.innerHTML = html;
}

function gotoPage(p) { currentPage = p; loadTorrents(); }

function onSearch() {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => { currentPage = 1; loadTorrents(); }, 300);
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

async function addTorrent() {
  const magnet = document.getElementById('magnet').value.trim();
  if (!magnet) return;
  const res = await api('/api/torrents/add', {
    method: 'POST', headers: {'Content-Type':'application/json'},
    body: JSON.stringify({magnet})
  });
  document.getElementById('addMsg').textContent = res.error || ('Added! Key: ' + res.unique_key);
  if (!res.error) document.getElementById('magnet').value = '';
  currentPage = 1;
  loadTorrents();
}

async function pauseTorrent(id) {
  await api(`/api/torrents/${id}/pause`, {method:'POST'});
  loadTorrents();
}

async function resumeTorrent(id) {
  await api(`/api/torrents/${id}/resume`, {method:'POST'});
  loadTorrents();
}

async function removeTorrent(id) {
  if (!confirm('Remove torrent from Transmission? File will stay on disk.')) return;
  await api(`/api/torrents/${id}/remove`, {method:'DELETE'});
  loadTorrents();
}

async function deleteFile(id) {
  if (!confirm('Delete the file from disk AND remove torrent from Transmission?')) return;
  const res = await api(`/api/torrents/${id}/delete-file`, {method:'POST'});
  if (res.error) alert(res.error);
  loadTorrents();
}

async function resubmit(id) {
  if (!confirm('Resubmit this magnet link to Transmission?')) return;
  const res = await api(`/api/torrents/${id}/resubmit`, {method:'POST'});
  if (res.error) alert(res.error);
  loadTorrents();
}

loadTorrents();
setInterval(loadTorrents, 5000);
</script>
</body>
</html>
HTMLEOF

# --- templates/play.html ---
cat > "$APP_DIR/templates/play.html" <<'HTMLEOF'
<!DOCTYPE html>
<html><head><title>Play {{ filename }}</title></head>
<body style="background:#000;color:#fff;margin:0;padding:20px;">
<h3>{{ filename }}</h3>
<video controls autoplay style="width:100%;max-height:90vh;">
  <source src="/stream/{{ filename }}" type="video/mp4">
  Your browser does not support video.
</video>
<p><a href="/" style="color:#8cf;">Back to Dashboard</a></p>
</body></html>
HTMLEOF

cat > "$APP_DIR/requirements.txt" <<'REQEOF'
flask
REQEOF

echo "=== [4/6] Installing Flask in venv ==="
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet flask

cat > /etc/systemd/system/transmission-dashboard.service <<EOF
[Unit]
Description=Transmission Dashboard Flask App
After=network.target transmission-daemon.service

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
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
systemctl restart transmission-dashboard

# ============================================================
# PART 3: Cloudflare Tunnel (http2)
# ============================================================
echo "=== [5/6] Setting up Cloudflare Tunnel (http2) ==="
if ! command -v cloudflared &>/dev/null; then
    curl -fsSL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb -o /tmp/cloudflared.deb
    dpkg -i /tmp/cloudflared.deb
    rm -f /tmp/cloudflared.deb
fi

pkill -f 'cloudflared tunnel' 2>/dev/null || true
nohup cloudflared tunnel --url http://localhost:5000 --protocol http2 > /tmp/cloudflared.log 2>&1 &

echo "=== [6/6] Waiting for tunnel URL ==="
sleep 5
TUNNEL_URL=$(grep -oP 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' /tmp/cloudflared.log | head -1)

echo ""
echo "========================================="
echo "SETUP COMPLETE"
echo "========================================="
echo "Local Dashboard:  http://localhost:5000"
echo "Health:           http://localhost:5000/health"
echo "Login:            admin / admin123"
echo "Download folder:  $DOWNLOAD_DIR"
echo "Incomplete dir:   $INCOMPLETE_DIR"
if [ -n "$TUNNEL_URL" ]; then
    echo "Public URL:       $TUNNEL_URL"
else
    echo "Tunnel URL not yet detected. Check: tail -f /tmp/cloudflared.log"
fi
echo ""
echo "Stop: sudo systemctl stop transmission-dashboard transmission-daemon; pkill -f 'cloudflared tunnel'"
