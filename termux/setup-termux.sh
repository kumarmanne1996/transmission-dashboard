#!/data/data/com.termux/files/usr/bin/bash
set -e

# ============================================================
# FINAL ONE-SHOT TERMUX SETUP
# Transmission + Flask Dashboard + Cloudflare Quick Tunnel
# ============================================================

# ---------- 1. USER INPUT PROMPTS ----------
echo "=== Configuration ==="

read -p "Download directory [default: ~/storage/downloads/transmission]: " INPUT_DL
DOWNLOAD_DIR="${INPUT_DL:-$HOME/storage/downloads/transmission}"

read -p "Transmission RPC port [default: 9091]: " INPUT_RPC
RPC_PORT="${INPUT_RPC:-9091}"

read -p "Enable RPC authentication? (y/n) [default: n]: " INPUT_AUTH
if [[ "$INPUT_AUTH" =~ ^[Yy]$ ]]; then
    read -p "RPC username: " RPC_USER
    read -s -p "RPC password: " RPC_PASS
    echo
    AUTH_REQUIRED="true"
else
    RPC_USER=""
    RPC_PASS=""
    AUTH_REQUIRED="false"
fi

read -p "Max storage cap in GB [default: 15]: " INPUT_MAX
MAX_GB="${INPUT_MAX:-15}"

read -p "Enable GoFile upload? (y/n) [default: y]: " INPUT_GOFILE
if [[ "$INPUT_GOFILE" =~ ^[Nn]$ ]]; then
    DELETE_AFTER_UPLOAD="false"
else
    DELETE_AFTER_UPLOAD="true"
fi

# ---------- 2. PATHS ----------
APP_DIR="$HOME/transmission-dashboard"
CONFIG_DIR="$HOME/.config/transmission-daemon"
CONFIG_FILE="$CONFIG_DIR/settings.json"

# ---------- 3. STOP EXISTING SERVICES ----------
echo "=== [0/8] Stopping any running services ==="
sv down transmission 2>/dev/null || true
pkill -f "transmission-daemon" 2>/dev/null || true
pkill -f "flask run" 2>/dev/null || true
pkill -f "python3 -m flask" 2>/dev/null || true
pkill -f "start-dashboard.sh" 2>/dev/null || true
pkill -f "cloudflared tunnel" 2>/dev/null || true
pkill -f "cloudflared" 2>/dev/null || true

if command -v lsof >/dev/null 2>&1; then
    for p in 5000 "$RPC_PORT"; do
        lsof -ti:"$p" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
    done
fi

sleep 3
rm -f "$CONFIG_DIR/transmission.lock" 2>/dev/null || true

# ---------- 4. STORAGE PERMISSION ----------
echo "=== [1/8] Requesting storage permission ==="
termux-setup-storage || true
sleep 2

# ---------- 5. CLEANUP APP DIR ----------
echo "=== [2/8] Cleaning up old installation ==="
rm -rf "$APP_DIR" 2>/dev/null || true
rm -f "$HOME/cloudflared.log" "$HOME/dashboard.log" "$HOME/transmission.log" 2>/dev/null || true
mkdir -p "$DOWNLOAD_DIR"

# ---------- 6. INSTALL DEPENDENCIES ----------
echo "=== [3/8] Installing dependencies ==="
pkg update -y
pkg install -y transmission python python-pip sqlite curl cloudflared

# Termux-safe: do NOT upgrade pip itself
pip install flask requests requests-toolbelt

# ---------- 7. CONFIGURE AND START TRANSMISSION ----------
echo "=== [4/8] Configuring Transmission ==="
mkdir -p "$CONFIG_DIR"

python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" "$RPC_PORT" "$AUTH_REQUIRED" "$RPC_USER" "$RPC_PASS" <<'PYEOF'
import json, sys, os

path, dl_dir, port, auth, user, password = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4] == "true", sys.argv[5], sys.argv[6]

if os.path.exists(path):
    with open(path, 'r') as f:
        cfg = json.load(f)
else:
    cfg = {}

cfg.update({
    "download-dir": dl_dir,
    "rpc-port": port,
    "rpc-authentication-required": auth,
    "rpc-username": user,
    "rpc-password": password,
    "rpc-whitelist-enabled": False,
    "rpc-whitelist": "0.0.0.0",
    "rpc-host-whitelist-enabled": False,
    "rpc-host-whitelist": "",
    "rpc-enabled": True,
    "incomplete-dir-enabled": False,
    "umask": 0
})

with open(path, 'w') as f:
    json.dump(cfg, f, indent=2)
PYEOF

nohup transmission-daemon -f --config-dir "$CONFIG_DIR" > "$HOME/transmission.log" 2>&1 &
sleep 3

if ! pgrep -f "transmission-daemon" > /dev/null; then
    echo "ERROR: transmission-daemon did not start. Check $HOME/transmission.log"
    tail -20 "$HOME/transmission.log" 2>/dev/null || true
    exit 1
fi

HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    "http://127.0.0.1:${RPC_PORT}/transmission/rpc" 2>/dev/null || echo "000")
if [ "$HTTP_CODE" = "409" ] || [ "$HTTP_CODE" = "401" ] || [ "$HTTP_CODE" = "200" ]; then
    echo "✅ Transmission RPC is responding (HTTP $HTTP_CODE)"
else
    echo "WARNING: Transmission RPC returned HTTP $HTTP_CODE. Check $HOME/transmission.log"
fi

# ---------- 8. DEPLOY EMBEDDED FLASK APPLICATION ----------
echo "=== [5/8] Deploying Flask dashboard ==="
mkdir -p "$APP_DIR/templates"

# >>> EMBEDDED app.py (with robust RPC + all routes) <<<
cat > "$APP_DIR/app.py" <<'PYEOF'
import os
import json
import uuid
import sqlite3
import time
import threading
import urllib.request
import urllib.error
from pathlib import Path
from datetime import datetime
from functools import wraps
import re

import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import Flask, render_template, request, jsonify, redirect, url_for, session

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path("__DOWNLOAD_DIR__")
DB_PATH = Path(__file__).parent / "dashboard.db"
MAX_DOWNLOAD_SIZE_GB = __MAX_GB__
TRANSMISSION_RPC = "http://localhost:__RPC_PORT__/transmission/rpc"
GOFILE_API = "https://upload.gofile.io/uploadFile"
PER_PAGE = 50
VIDEO_EXTS = ('.mp4', '.mkv')
PROTECTED_EXTS = ('.mp4', '.mkv', '.part', '.!qB')
CLEANUP_AGE_SECONDS = 300
DELETE_AFTER_UPLOAD = __DELETE_AFTER_UPLOAD__

USERS = {
    "admin": {"password": os.environ.get("ADMIN_PASS", "admin123"), "role": "admin"},
    "user": {"password": os.environ.get("USER_PASS", "user123"), "role": "user"},
}

upload_lock = threading.Lock()

# ---------- Robust Transmission RPC with session-ID caching ----------
_transmission_session_id = None
_transmission_session_lock = threading.Lock()

def _get_session_id():
    with _transmission_session_lock:
        return _transmission_session_id

def _set_session_id(sid):
    global _transmission_session_id
    with _transmission_session_lock:
        _transmission_session_id = sid

def transmission_request(method, arguments=None, _retry=True):
    payload = {"method": method, "arguments": arguments or {}}
    data = json.dumps(payload).encode()
    req = urllib.request.Request(TRANSMISSION_RPC, data=data, method="POST")
    req.add_header("Content-Type", "application/json")

    sid = _get_session_id()
    if sid:
        req.add_header("X-Transmission-Session-Id", sid)

    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        if e.code == 409 and _retry:
            new_sid = e.headers.get("X-Transmission-Session-Id")
            if not new_sid:
                body = e.read().decode(errors="ignore")
                m = re.search(r'X-Transmission-Session-Id:\s*([A-Za-z0-9+/=]+)', body)
                if m:
                    new_sid = m.group(1)
            if new_sid:
                _set_session_id(new_sid)
                return transmission_request(method, arguments, _retry=False)
        raise

def get_torrents():
    try:
        result = transmission_request("torrent-get", {
            "fields": ["id", "name", "percentDone", "rateDownload", "totalSize", "status", "downloadDir", "files"]
        })
        return result.get("arguments", {}).get("torrents", [])
    except Exception:
        return []

def add_torrent_to_transmission(magnet):
    try:
        result = transmission_request("torrent-add", {"filename": magnet})
        args = result.get("arguments", {})
        return args.get("torrent-added") or args.get("torrent-duplicate")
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

# ---------- Database ----------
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
            torrent_removed INTEGER DEFAULT 0,
            upload_status TEXT DEFAULT 'not_started',
            upload_progress INTEGER DEFAULT 0,
            gofile_url TEXT,
            upload_error TEXT,
            added_by TEXT DEFAULT 'user'
        )
    """)
    conn.commit()
    conn.close()

init_db()

def update_torrent(entry_id, **fields):
    if not fields:
        return
    cols = ", ".join(f"{k}=?" for k in fields)
    vals = list(fields.values()) + [entry_id]
    conn = get_db()
    conn.execute(f"UPDATE torrents SET {cols} WHERE id=?", vals)
    conn.commit()
    conn.close()

# ---------- Auth ----------
def login_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        if not session.get("logged_in"):
            return redirect(url_for("login"))
        return f(*args, **kwargs)
    return decorated

def admin_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        if not session.get("logged_in"):
            return redirect(url_for("login"))
        if session.get("role") != "admin":
            return jsonify({"error": "Admin only"}), 403
        return f(*args, **kwargs)
    return decorated

@app.context_processor
def inject_user():
    return {
        "current_user": session.get("username"),
        "current_role": session.get("role"),
        "is_admin": session.get("role") == "admin",
    }

@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        u = request.form.get("username", "").strip()
        p = request.form.get("password", "")
        user = USERS.get(u)
        if user and user["password"] == p:
            session["logged_in"] = True
            session["username"] = u
            session["role"] = user["role"]
            return redirect(url_for("dashboard"))
        return render_template("login.html", error="Invalid credentials")
    return render_template("login.html", error=None)

@app.route("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))

# ---------- File helpers ----------
def get_folder_size(path):
    total = 0
    if path.is_dir():
        for root, dirs, files in os.walk(path):
            for f in files:
                try:
                    total += os.path.getsize(os.path.join(root, f))
                except OSError:
                    pass
    return total

def find_video_files_for_torrent(tid):
    try:
        result = transmission_request("torrent-get", {
            "ids": [tid], "fields": ["files", "downloadDir"]
        })
        args = result.get("arguments", {})
        torrents = args.get("torrents", [])
        if not torrents:
            return []
        t = torrents[0]
        ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
        videos = []
        for f in t.get("files", []):
            name = f.get("name", "")
            if not name.lower().endswith(VIDEO_EXTS):
                continue
            full = ddir / name
            if full.is_file() and full.stat().st_size > 0:
                videos.append((full.stat().st_size, str(full)))
        videos.sort(reverse=True)
        return [v[1] for v in videos]
    except Exception:
        return []

# ---------- GoFile upload ----------
def upload_to_gofile(file_path, progress_callback=None):
    file_path = Path(file_path)
    file_size = file_path.stat().st_size
    last_percent = -1
    with open(file_path, "rb") as fh:
        encoder = MultipartEncoder(
            fields={"file": (file_path.name, fh, "application/octet-stream")}
        )
        def update_progress(monitor):
            nonlocal last_percent
            if monitor.len:
                percent = min(99, int((monitor.bytes_read / monitor.len) * 100))
                if percent != last_percent:
                    last_percent = percent
                    if progress_callback:
                        progress_callback(percent)
        monitor = MultipartEncoderMonitor(encoder, update_progress)
        response = requests.post(
            GOFILE_API,
            data=monitor,
            headers={"Content-Type": monitor.content_type},
            timeout=(30, 3600),
        )
        response.raise_for_status()
        data = response.json()
        if data.get("status") != "ok":
            raise RuntimeError(data.get("message", "Upload failed"))
        file_data = data.get("data", {})
        link = file_data.get("downloadPage") or file_data.get("link")
        if not link:
            raise RuntimeError("No download URL returned")
        return {
            "file_name": file_data.get("fileName") or file_data.get("name") or file_path.name,
            "size_bytes": file_data.get("size") or file_size,
            "link": link,
        }

# ---------- Upload worker ----------
def process_uploads():
    if not upload_lock.acquire(blocking=False):
        return
    try:
        conn = get_db()
        row = conn.execute("""
            SELECT * FROM torrents
            WHERE upload_status IN ('not_started', 'failed')
              AND file_deleted = 0
              AND transmission_id IS NOT NULL
            ORDER BY id ASC LIMIT 1
        """).fetchone()
        conn.close()
        if not row:
            return
        t_list = get_torrents()
        t_by_id = {t["id"]: t for t in t_list}
        t = t_by_id.get(row["transmission_id"])
        if not t or t.get("percentDone", 0) < 1.0:
            return
        videos = find_video_files_for_torrent(row["transmission_id"])
        if not videos:
            return
        file_path = Path(videos[0])
        if file_path.suffix.lower() == ".part":
            return
        try:
            rel = str(file_path.relative_to(DOWNLOAD_DIR))
        except ValueError:
            rel = str(file_path)
        update_torrent(
            row["id"],
            upload_status="uploading",
            upload_progress=0,
            upload_error=None,
            file_path=rel,
            size_bytes=file_path.stat().st_size,
        )
        def progress_cb(pct):
            update_torrent(row["id"], upload_progress=pct)
        try:
            result = upload_to_gofile(file_path, progress_callback=progress_cb)
            update_torrent(
                row["id"],
                upload_status="completed",
                upload_progress=100,
                gofile_url=result["link"],
                upload_error=None,
            )
            if DELETE_AFTER_UPLOAD:
                try:
                    file_path.unlink()
                except OSError:
                    pass
                if row["transmission_id"]:
                    remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
                update_torrent(row["id"], torrent_removed=1, file_path=None, file_deleted=1)
        except Exception as e:
            update_torrent(
                row["id"],
                upload_status="failed",
                upload_error=str(e)[:500],
                upload_progress=0,
            )
    finally:
        upload_lock.release()

def upload_worker():
    while True:
        try:
            process_uploads()
        except Exception:
            pass
        time.sleep(30)

threading.Thread(target=upload_worker, daemon=True).start()

# ---------- Storage cap worker ----------
def enforce_cap_once():
    if not DOWNLOAD_DIR.is_dir():
        return
    conn = get_db()
    uploading_rows = conn.execute(
        "SELECT file_path FROM torrents WHERE upload_status='uploading' AND file_path IS NOT NULL"
    ).fetchall()
    uploading = set(r["file_path"] for r in uploading_rows)
    conn.close()

    files = []
    for root, dirs, fnames in os.walk(DOWNLOAD_DIR):
        for fn in fnames:
            full = Path(root) / fn
            try:
                st = full.stat()
                rel = str(full.relative_to(DOWNLOAD_DIR))
                if rel in uploading:
                    continue
                files.append((st.st_mtime, st.st_size, full, rel))
            except (OSError, ValueError):
                pass

    total = sum(f[1] for f in files)
    cap = MAX_DOWNLOAD_SIZE_GB * 1024**3
    if total <= cap:
        return

    files.sort(key=lambda x: x[0])
    for mtime, size, full, rel in files:
        if total <= cap:
            break
        try:
            full.unlink()
            total -= size
            print(f"[cap] deleted {full} (total now {total/1024**3:.2f} GB)", flush=True)
            conn = get_db()
            rows = conn.execute(
                "SELECT id, transmission_id FROM torrents WHERE file_path=?", (rel,)
            ).fetchall()
            tids_removed = set()
            for r in rows:
                if r["transmission_id"] and r["transmission_id"] not in tids_removed:
                    remove_torrent_from_transmission(r["transmission_id"], delete_local=False)
                    tids_removed.add(r["transmission_id"])
                conn.execute(
                    "UPDATE torrents SET file_deleted=1, torrent_removed=1, file_path=NULL WHERE id=?",
                    (r["id"],)
                )
            conn.commit()
            conn.close()
            parent = full.parent
            if parent != DOWNLOAD_DIR and not os.listdir(parent):
                try:
                    parent.rmdir()
                except OSError:
                    pass
        except OSError:
            pass

def cap_worker():
    while True:
        enforce_cap_once()
        time.sleep(30)

threading.Thread(target=cap_worker, daemon=True).start()

# ---------- System info ----------
def get_battery_info():
    import glob
    for bat in sorted(glob.glob('/sys/class/power_supply/BAT*')):
        try:
            capacity = open(os.path.join(bat, 'capacity')).read().strip()
            status = open(os.path.join(bat, 'status')).read().strip()
            return {"present": True, "percent": int(capacity), "status": status}
        except Exception:
            continue
    return {"present": False}

def get_storage_info():
    import shutil
    result = {}
    try:
        usage = shutil.disk_usage('/')
        result['root'] = {
            'total_gb': round(usage.total / (1024**3), 2),
            'used_gb': round(usage.used / (1024**3), 2),
            'free_gb': round(usage.free / (1024**3), 2),
            'percent': round(usage.used / usage.total * 100, 1),
        }
    except Exception:
        pass
    try:
        result['downloads_gb'] = round(get_folder_size(DOWNLOAD_DIR) / (1024**3), 2)
    except Exception:
        pass
    return result

def get_hyderabad_weather():
    url = (
        "https://api.open-meteo.com/v1/forecast?"
        "latitude=17.3850&longitude=78.4867"
        "&current=temperature_2m,relative_humidity_2m,wind_speed_10m,weather_code"
        "&timezone=Asia/Kolkata"
    )
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = json.loads(resp.read().decode())
            c = data.get("current", {})
            return {
                "city": "Hyderabad",
                "temperature": c.get("temperature_2m"),
                "humidity": c.get("relative_humidity_2m"),
                "wind_speed": c.get("wind_speed_10m"),
                "weather_code": c.get("weather_code"),
                "time": c.get("time"),
            }
    except Exception:
        return {}

# ---------- Routes ----------
@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html", user=session.get("username"), role=session.get("role"))

@app.route("/api/items", methods=["GET"])
@login_required
def api_items():
    conn = get_db()
    rows = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()
    return jsonify([dict(r) for r in rows])

@app.route("/api/add", methods=["POST"])
@login_required
def api_add():
    data = request.get_json() or {}
    magnet = data.get("magnet", "").strip()
    name = data.get("name", "Unnamed")
    if not magnet:
        return jsonify({"error": "Magnet required"}), 400
    unique_key = str(uuid.uuid4())[:8]
    t = add_torrent_to_transmission(magnet)
    transmission_id = t.get("id") if t else None
    conn = get_db()
    try:
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (unique_key, magnet, name, datetime.now().isoformat(), transmission_id, session.get("username", "user"))
        )
        conn.commit()
    except sqlite3.IntegrityError:
        conn.close()
        return jsonify({"error": "Already exists"}), 400
    conn.close()
    return jsonify({"success": True, "unique_key": unique_key, "name": name})

@app.route("/api/items/<int:entry_id>/pause", methods=["POST"])
@login_required
def api_pause(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    return jsonify({"success": stop_torrent(row["transmission_id"])})

@app.route("/api/items/<int:entry_id>/resume", methods=["POST"])
@login_required
def api_resume(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    return jsonify({"success": start_torrent(row["transmission_id"])})

@app.route("/api/items/<int:entry_id>/remove", methods=["DELETE"])
@admin_required
def api_remove(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    if row["transmission_id"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE transmission_id=? AND id=?",
            (row["transmission_id"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
        conn.execute("UPDATE torrents SET torrent_removed=1 WHERE id=?", (entry_id,))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/items/<int:entry_id>/delete-file", methods=["POST"])
@admin_required
def api_delete_file(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    if row["file_path"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE file_path=? AND id!=?",
            (row["file_path"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            full = DOWNLOAD_DIR / row["file_path"]
            if full.is_file():
                try:
                    full.unlink()
                    parent = full.parent
                    if parent != DOWNLOAD_DIR and not os.listdir(parent):
                        try:
                            parent.rmdir()
                        except OSError:
                            pass
                except OSError as e:
                    conn.close()
                    return jsonify({"error": str(e)}), 500
    if row["transmission_id"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE transmission_id=? AND id!=?",
            (row["transmission_id"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
    conn.execute(
        "UPDATE torrents SET file_deleted=1, torrent_removed=1, file_path=NULL WHERE id=?",
        (entry_id,)
    )
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/items/<int:entry_id>/delete-entry", methods=["POST"])
@admin_required
def api_delete_entry(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    if row["transmission_id"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE transmission_id=? AND id!=?",
            (row["transmission_id"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
    if row["file_path"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE file_path=? AND id!=?",
            (row["file_path"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            full = DOWNLOAD_DIR / row["file_path"]
            if full.is_file():
                try:
                    full.unlink()
                    parent = full.parent
                    if parent != DOWNLOAD_DIR and not os.listdir(parent):
                        try:
                            parent.rmdir()
                        except OSError:
                            pass
                except OSError:
                    pass
    conn.execute("DELETE FROM torrents WHERE id=?", (entry_id,))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/items/<int:entry_id>/resubmit", methods=["POST"])
@login_required
def api_resubmit(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row:
        return jsonify({"error": "Not found"}), 404
    if row["transmission_id"]:
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
    t = add_torrent_to_transmission(row["magnet"])
    new_tid = t.get("id") if t else None
    conn = get_db()
    conn.execute(
        "UPDATE torrents SET transmission_id=?, upload_status='not_started', upload_progress=0, "
        "gofile_url=NULL, upload_error=NULL, file_deleted=0, torrent_removed=0 WHERE id=?",
        (new_tid, entry_id)
    )
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/api/system", methods=["GET"])
@login_required
def api_system():
    return jsonify({
        "battery": get_battery_info(),
        "storage": get_storage_info(),
        "weather": get_hyderabad_weather(),
    })

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
PYEOF

# Inject user-defined values into app.py  (boolean fix)
python3 - "$APP_DIR/app.py" "$DOWNLOAD_DIR" "$RPC_PORT" "$MAX_GB" "$DELETE_AFTER_UPLOAD" <<'PYEOF'
import sys
app_path, dl_dir, rpc_port, max_gb, delete_after = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]

with open(app_path, 'r') as f:
    content = f.read()

content = content.replace('__DOWNLOAD_DIR__', dl_dir)
content = content.replace('__RPC_PORT__', rpc_port)
content = content.replace('__MAX_GB__', max_gb)

delete_bool = "True" if delete_after.lower() == "true" else "False"
content = content.replace('__DELETE_AFTER_UPLOAD__', delete_bool)

with open(app_path, 'w') as f:
    f.write(content)

print(f"app.py patched: DELETE_AFTER_UPLOAD = {delete_bool}")
PYEOF

# ---------- 9. EMBEDDED TEMPLATES ----------
cat > "$APP_DIR/templates/login.html" <<'HTML'
<!DOCTYPE html>
<html>
<head><title>Transmission Dashboard - Login</title>
<style>body{font-family:sans-serif;display:flex;justify-content:center;align-items:center;height:100vh;margin:0;background:#f0f2f5}form{background:#fff;padding:2rem;border-radius:8px;box-shadow:0 2px 10px rgba(0,0,0,.1);width:300px}input{width:100%;padding:.5rem;margin:.5rem 0;border:1px solid #ccc;border-radius:4px;box-sizing:border-box}button{width:100%;padding:.5rem;background:#007bff;color:#fff;border:none;border-radius:4px;cursor:pointer}.error{color:red}</style>
</head>
<body>
<form method="post">
<h2>Login</h2>
{% if error %}<p class="error">{{ error }}</p>{% endif %}
<input name="username" placeholder="Username" required>
<input name="password" type="password" placeholder="Password" required>
<button type="submit">Sign in</button>
</form>
</body>
</html>
HTML

cat > "$APP_DIR/templates/dashboard.html" <<'HTML'
<!DOCTYPE html>
<html>
<head>
<title>Transmission Dashboard</title>
<style>
body{font-family:sans-serif;margin:0;padding:0;background:#f0f2f5}
.header{background:#007bff;color:#fff;padding:1rem;display:flex;justify-content:space-between;align-items:center}
.container{padding:1rem}
table{width:100%;border-collapse:collapse;background:#fff}
th,td{padding:.5rem;border:1px solid #ddd;text-align:left}
th{background:#f8f9fa}
button{padding:.25rem .5rem;margin:.1rem;cursor:pointer}
.add-form{background:#fff;padding:1rem;margin-bottom:1rem;border-radius:8px;box-shadow:0 2px 5px rgba(0,0,0,.1)}
.add-form input[type=text]{width:70%;padding:.5rem;border:1px solid #ccc;border-radius:4px}
.add-form button{padding:.5rem 1rem;background:#28a745;color:#fff;border:none;border-radius:4px;cursor:pointer}
</style>
</head>
<body>
<div class="header">
<h1>Transmission Dashboard</h1>
<span>Logged in as {{ user }} ({{ role }}) · <a href="/logout" style="color:#fff">Logout</a></span>
</div>
<div class="container">

<!-- MAGNET LINK INPUT FORM -->
<div class="add-form">
<h2>Add Torrent</h2>
<form id="addForm">
<input type="text" id="magnetInput" placeholder="Paste magnet link here..." required>
<button type="submit">Add</button>
</form>
<div id="addMessage" style="margin-top:.5rem;color:green;"></div>
</div>

<h2>Torrents</h2>
<table id="torrents">
<thead><tr><th>Name</th><th>Status</th><th>Progress</th><th>Actions</th></tr></thead>
<tbody></tbody>
</table>
</div>

<script>
async function load() {
    try {
        const res = await fetch('/api/items');
        const data = await res.json();
        const tbody = document.querySelector('#torrents tbody');
        tbody.innerHTML = '';
        data.forEach(item => {
            const tr = document.createElement('tr');
            tr.innerHTML = `
                <td>${item.name || 'N/A'}</td>
                <td>${item.upload_status || 'N/A'}</td>
                <td>${item.upload_progress || 0}%</td>
                <td>
                    <button onclick="pause(${item.id})">Pause</button>
                    <button onclick="resume(${item.id})">Resume</button>
                </td>
            `;
            tbody.appendChild(tr);
        });
    } catch (e) { console.error(e); }
}

async function pause(id) {
    await fetch(`/api/items/${id}/pause`, {method:'POST'});
    load();
}
async function resume(id) {
    await fetch(`/api/items/${id}/resume`, {method:'POST'});
    load();
}

document.getElementById('addForm').addEventListener('submit', async function(e) {
    e.preventDefault();
    const magnet = document.getElementById('magnetInput').value.trim();
    const msgDiv = document.getElementById('addMessage');
    if (!magnet) {
        msgDiv.textContent = 'Please enter a magnet link.';
        msgDiv.style.color = 'red';
        return;
    }
    try {
        const res = await fetch('/api/add', {
            method: 'POST',
            headers: {'Content-Type': 'application/json'},
            body: JSON.stringify({magnet: magnet})
        });
        const data = await res.json();
        if (res.ok && data.success) {
            msgDiv.textContent = 'Torrent added successfully!';
            msgDiv.style.color = 'green';
            document.getElementById('magnetInput').value = '';
            load();
        } else {
            msgDiv.textContent = data.error || 'Failed to add torrent.';
            msgDiv.style.color = 'red';
        }
    } catch (err) {
        msgDiv.textContent = 'Network error.';
        msgDiv.style.color = 'red';
    }
});

load();
setInterval(load, 5000);
</script>
</body>
</html>
HTML

echo "=== [6/8] Templates deployed ==="

# ---------- 10. CREATE START SCRIPT ----------
cat > "$HOME/start-dashboard.sh" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
cd "$APP_DIR"
export FLASK_APP=app.py
export FLASK_ENV=production
python3 -m flask run --host=0.0.0.0 --port=5000
EOF
chmod +x "$HOME/start-dashboard.sh"

# ---------- 11. START FLASK DASHBOARD ----------
echo "=== [7/8] Starting Flask dashboard ==="
nohup "$HOME/start-dashboard.sh" > "$HOME/dashboard.log" 2>&1 &
sleep 3

if ! curl -s http://127.0.0.1:5000 > /dev/null; then
    echo "ERROR: Dashboard did not start. Check $HOME/dashboard.log"
    tail -20 "$HOME/dashboard.log" 2>/dev/null || true
    exit 1
fi
echo "✅ Dashboard is running on http://127.0.0.1:5000"

# ---------- 12. START CLOUDFLARE QUICK TUNNEL ----------
echo "=== [8/8] Starting Cloudflare Quick Tunnel ==="
nohup cloudflared tunnel --url http://127.0.0.1:5000 > "$HOME/cloudflared.log" 2>&1 &

echo "Waiting for Cloudflare tunnel URL..."
TUNNEL_URL=""
for i in $(seq 1 30); do
    if grep -q "trycloudflare.com" "$HOME/cloudflared.log" 2>/dev/null; then
        TUNNEL_URL=$(grep -oE 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' "$HOME/cloudflared.log" | head -1)
        break
    fi
    sleep 1
done

if [ -z "$TUNNEL_URL" ]; then
    echo "WARNING: Cloudflare tunnel URL not found. Check $HOME/cloudflared.log"
    echo "Local dashboard still available: http://127.0.0.1:5000"
else
    echo ""
    echo "============================================================"
    echo "✅ SETUP COMPLETE"
    echo "============================================================"
    echo "Transmission RPC : http://127.0.0.1:$RPC_PORT"
    echo "Local dashboard  : http://127.0.0.1:5000"
    echo "Public dashboard : $TUNNEL_URL"
    echo ""
    echo "Login credentials (default):"
    echo "  Admin: admin / admin123"
    echo "  User : user  / user123"
    echo "============================================================"
    echo ""
    echo "Logs:"
    echo "  $HOME/transmission.log"
    echo "  $HOME/dashboard.log"
    echo "  $HOME/cloudflared.log"
fi

echo "=== Setup finished ==="
