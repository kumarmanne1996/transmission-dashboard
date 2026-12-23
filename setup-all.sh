#!/bin/bash
set -e

# ============================================================
# CONFIG
# ============================================================
USER_HOME="/home/kumar"
DOWNLOADS_PARENT="$USER_HOME/Downloads"
DOWNLOAD_DIR="$DOWNLOADS_PARENT/torrent_downloads"
CONFIG_FILE="/etc/transmission-daemon/settings.json"
RESUME_DIR="/var/lib/transmission-daemon/.config/transmission-daemon/resume"
APP_DIR="/opt/transmission-dashboard"

# ============================================================
# PART 0: Clean up everything except torrent_downloads
# ============================================================
echo "=== [0/6] Cleaning filesystem ==="
rm -rf /var/lib/transmission-daemon/downloads 2>/dev/null || true
rm -rf /var/lib/transmission-daemon/incomplete 2>/dev/null || true
rm -rf "$APP_DIR" 2>/dev/null || true
rm -f /tmp/cloudflared.log 2>/dev/null || true

mkdir -p "$DOWNLOAD_DIR"

# Remove anything in ~/Downloads except torrent_downloads
if [ -d "$DOWNLOADS_PARENT" ]; then
    find "$DOWNLOADS_PARENT" -mindepth 1 -maxdepth 1 \
        ! -name "torrent_downloads" \
        -exec rm -rf {} + 2>/dev/null || true
fi

# ============================================================
# PART 1: Transmission
# ============================================================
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
chown -R debian-transmission:debian-transmission "$DOWNLOAD_DIR"
find "$DOWNLOAD_DIR" -type d -exec chmod 775 {} \; 2>/dev/null || true
find "$DOWNLOAD_DIR" -type f -exec chmod 664 {} \; 2>/dev/null || true
chmod g+s "$DOWNLOAD_DIR"

# Fix resume paths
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

python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" <<'EOF'
import json, sys
path, dl_dir = sys.argv[1], sys.argv[2]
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
cfg['incomplete-dir-enabled'] = False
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
EOF
    systemctl reload apparmor 2>/dev/null || true
fi

systemctl enable transmission-daemon
systemctl start transmission-daemon

# ============================================================
# PART 2: Flask app
# ============================================================
echo "=== [3/6] Creating Flask app at $APP_DIR ==="
mkdir -p "$APP_DIR/templates"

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
import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import Flask, render_template, request, jsonify, redirect, url_for, session, send_file, abort

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path("/home/kumar/Downloads/torrent_downloads")
DB_PATH = Path(__file__).parent / "dashboard.db"
MAX_DOWNLOAD_SIZE_GB = 15
TRANSMISSION_RPC = "http://localhost:9091/transmission/rpc"
GOFILE_API = "https://upload.gofile.io/uploadFile"
PER_PAGE = 50
VIDEO_EXTS = ('.mp4', '.mkv')
PROTECTED_EXTS = ('.mp4', '.mkv', '.part', '.!qB')
CLEANUP_AGE_SECONDS = 300
DELETE_AFTER_UPLOAD = os.environ.get("DELETE_AFTER_UPLOAD", "false").lower() == "true"

USERS = {
    "admin": {"password": os.environ.get("ADMIN_PASS", "admin123"), "role": "admin"},
    "user":  {"password": os.environ.get("USER_PASS",  "user123"),  "role": "user"},
}

upload_lock = threading.Lock()

# ============================================================
# Database
# ============================================================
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

# ============================================================
# Auth
# ============================================================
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

# ============================================================
# Transmission RPC
# ============================================================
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
                       "totalSize", "status", "downloadDir", "files"]
        })
        return result.get("arguments", {}).get("torrents", [])
    except Exception:
        return []

def add_torrent_to_transmission(magnet):
    """Returns torrent info dict — handles both new and duplicate responses."""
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

# ============================================================
# File helpers
# ============================================================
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
            "ids": [tid],
            "fields": ["files", "downloadDir"]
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

# ============================================================
# GoFile upload
# ============================================================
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

# ============================================================
# Upload worker — picks one not-uploaded entry, uploads, releases lock
# ============================================================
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

        # Torrent must be complete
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
        except Exception as e:
            print(f"[upload] error: {e}", flush=True)
        time.sleep(10)

threading.Thread(target=upload_worker, daemon=True).start()

# ============================================================
# Cleanup worker — delete non-video files
# ============================================================
def cleanup_worker():
    while True:
        try:
            now = time.time()
            for root, dirs, files in os.walk(DOWNLOAD_DIR):
                for f in files:
                    if f.lower().endswith(PROTECTED_EXTS):
                        continue
                    full = os.path.join(root, f)
                    try:
                        if now - os.path.getmtime(full) > CLEANUP_AGE_SECONDS:
                            os.remove(full)
                            print(f"[cleanup] removed {full}", flush=True)
                    except OSError:
                        pass
                try:
                    if root != str(DOWNLOAD_DIR) and not os.listdir(root):
                        os.rmdir(root)
                except OSError:
                    pass
        except Exception as e:
            print(f"[cleanup] error: {e}", flush=True)
        time.sleep(60)

threading.Thread(target=cleanup_worker, daemon=True).start()

# ============================================================
# Storage cap worker — keep total under 15GB
# ============================================================
def enforce_cap_once():
    """Delete oldest files until total <= 15GB. Skip files being uploaded."""
    try:
        conn = get_db()
        uploading_rows = conn.execute(
            "SELECT DISTINCT file_path FROM torrents WHERE upload_status='uploading' AND file_path IS NOT NULL"
        ).fetchall()
        uploading = set(r["file_path"] for r in uploading_rows)
        conn.close()

        files = []
        if DOWNLOAD_DIR.is_dir():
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

        files.sort(key=lambda x: x[0])  # oldest first

        for mtime, size, full, rel in files:
            if total <= cap:
                break
            try:
                full.unlink()
                total -= size
                print(f"[cap] deleted {full} (total now {total/1024**3:.2f} GB)", flush=True)
                conn = get_db()
                rows = conn.execute(
                    "SELECT id, transmission_id FROM torrents WHERE file_path=?",
                    (rel,)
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
    except Exception as e:
        print(f"[cap] error: {e}", flush=True)

def cap_worker():
    while True:
        enforce_cap_once()
        time.sleep(30)

threading.Thread(target=cap_worker, daemon=True).start()

# ============================================================
# System info
# ============================================================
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

# ============================================================
# Routes
# ============================================================
@app.route("/health")
def health():
    return jsonify({"status": "healthy",
                    "timestamp": datetime.now().isoformat(),
                    "weather": get_hyderabad_weather()})

@app.route("/api/system")
@login_required
def api_system():
    return jsonify({
        "battery": get_battery_info(),
        "storage": get_storage_info(),
        "timestamp": datetime.now().isoformat(),
    })

@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html")

@app.route("/api/items", methods=["GET"])
@login_required
def api_items():
    page = max(1, int(request.args.get("page", 1)))
    search = request.args.get("search", "").strip().lower()

    t_list = get_torrents()
    t_by_id = {t["id"]: t for t in t_list}

    conn = get_db()
    rows = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()

    out = []
    for row in rows:
        tid = row["transmission_id"]
        t = t_by_id.get(tid)
        in_tx = t is not None

        if not in_tx:
            d_state = "Removed"
            percent = 100 if row["upload_status"] == "completed" else 0
            speed = 0
            size = row["size_bytes"] or 0
            paused = False
        else:
            paused = (t.get("status") == 0)
            percent = t.get("percentDone", 0) * 100
            speed = t.get("rateDownload", 0)
            size = t.get("totalSize", 0) or row["size_bytes"] or 0
            if paused:
                d_state = "Paused"
            elif percent >= 100:
                d_state = "Complete"
            else:
                d_state = "Active"

        # Lazy file discovery — find video file as soon as it appears
        fp = row["file_path"]
        if not fp and t:
            ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
            for f in t.get("files", []):
                name = f.get("name", "")
                if not name.lower().endswith(VIDEO_EXTS):
                    continue
                full = ddir / name
                if full.is_file() and full.stat().st_size > 0:
                    try:
                        rel = str(full.relative_to(DOWNLOAD_DIR))
                        conn2 = get_db()
                        conn2.execute("UPDATE torrents SET file_path=? WHERE id=?", (rel, row["id"]))
                        conn2.commit()
                        conn2.close()
                        fp = rel
                        break
                    except ValueError:
                        pass

        file_exists = False
        if fp:
            full = DOWNLOAD_DIR / fp
            file_exists = full.is_file()

        if file_exists:
            f_state = "Present"
        elif row["upload_status"] == "completed":
            f_state = "Uploaded"
        elif row["file_deleted"] == 1:
            f_state = "Deleted"
        elif in_tx and percent >= 100:
            f_state = "Missing"
        else:
            f_state = "Pending"

        u_state = row["upload_status"] or "not_started"
        u_prog = row["upload_progress"] or 0
        gofile = row["gofile_url"]

        searchable = f"{row['unique_key']} {row['name'] or ''} {row['magnet']}".lower()
        if search and search not in searchable:
            continue

        can_resubmit = (
            d_state not in ("Active", "Paused")
            and u_state != "uploading"
        )

        out.append({
            "id": row["id"],
            "unique_key": row["unique_key"],
            "name": t["name"] if t else (row["name"] or "Unknown"),
            "size_bytes": size,
            "percent_done": percent,
            "download_speed_bps": speed,
            "added_at": row["added_at"],
            "download_state": d_state,
            "file_state": f_state,
            "upload_state": u_state,
            "upload_progress": u_prog,
            "gofile_url": gofile,
            "upload_error": row["upload_error"],
            "file_exists": file_exists,
            "file_path": fp,
            "in_tx": in_tx,
            "paused": paused,
            "can_resubmit": can_resubmit,
            "added_by": row["added_by"],
        })

    total = len(out)
    total_pages = max(1, (total + PER_PAGE - 1) // PER_PAGE)
    page = min(page, total_pages)
    start = (page - 1) * PER_PAGE

    return jsonify({
        "items": out[start:start + PER_PAGE],
        "page": page,
        "per_page": PER_PAGE,
        "total": total,
        "total_pages": total_pages,
    })

@app.route("/api/items/add", methods=["POST"])
@login_required
def api_add_item():
    data = request.get_json() or {}
    magnet = data.get("magnet", "").strip()
    if not magnet:
        return jsonify({"error": "Link required"}), 400

    total_size = get_folder_size(DOWNLOAD_DIR)
    cap = MAX_DOWNLOAD_SIZE_GB * 1024 * 1024 * 1024
    if total_size >= cap:
        enforce_cap_once()
        total_size = get_folder_size(DOWNLOAD_DIR)
        if total_size >= cap:
            return jsonify({"error": f"Storage full ({MAX_DOWNLOAD_SIZE_GB}GB cap). Delete files first."}), 400

    unique_key = uuid.uuid4().hex[:16].upper()
    added = add_torrent_to_transmission(magnet)
    transmission_id = added.get("id") if added else None
    name = added.get("name", "Unknown") if added else "Unknown"

    conn = get_db()
    try:
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) VALUES (?, ?, ?, ?, ?, ?)",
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
    """Remove torrent from Transmission only. File stays on disk. Entry stays in DB."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    if row["transmission_id"]:
        # Only remove if no other entry shares it
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE transmission_id=? AND id!=?",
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
    """Delete file from disk + remove torrent. Keep DB row for GoFile reference."""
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
    """Admin-only: delete DB entry + file + torrent completely."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404

    # Torrent only if not shared
    if row["transmission_id"]:
        other_refs = conn.execute(
            "SELECT COUNT(*) as c FROM torrents WHERE transmission_id=? AND id!=?",
            (row["transmission_id"], entry_id)
        ).fetchone()["c"]
        if other_refs == 0:
            remove_torrent_from_transmission(row["transmission_id"], delete_local=False)

    # File only if not shared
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

    # Remove old torrent if exists (to force fresh download if file was deleted)
    if row["transmission_id"] and (row["file_deleted"] or row["torrent_removed"]):
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)

    added = add_torrent_to_transmission(row["magnet"])
    if not added:
        return jsonify({"error": "Failed to add"}), 500

    conn = get_db()
    conn.execute("""
        UPDATE torrents SET
            transmission_id = ?,
            torrent_removed = 0,
            file_deleted = 0,
            upload_status = 'not_started',
            upload_progress = 0,
            gofile_url = NULL,
            upload_error = NULL,
            file_path = NULL,
            name = ?
        WHERE id = ?
    """, (added.get("id"), added.get("name", row["name"]), entry_id))
    conn.commit()
    conn.close()
    return jsonify({"success": True})

@app.route("/play/<path:filename>")
@login_required
def play_video(filename):
    full = (DOWNLOAD_DIR / filename).resolve()
    try:
        full.relative_to(DOWNLOAD_DIR.resolve())
    except ValueError:
        abort(400)
    if not full.is_file():
        abort(404)
    return render_template("play.html", filename=filename)

@app.route("/stream/<path:filename>")
@login_required
def stream_video(filename):
    full = (DOWNLOAD_DIR / filename).resolve()
    try:
        full.relative_to(DOWNLOAD_DIR.resolve())
    except ValueError:
        abort(400)
    if not full.is_file():
        abort(404)
    mime = "video/x-matroska" if filename.lower().endswith(".mkv") else "video/mp4"
    return send_file(str(full), mimetype=mime, conditional=True)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# --- login.html ---
cat > "$APP_DIR/templates/login.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8"><title>Sign in</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
    font-family: -apple-system, "Segoe UI", Roboto, sans-serif;
    background: linear-gradient(135deg, #667eea 0%, #764ba2 100%); }
  .card { background: #fff; padding: 32px 28px; border-radius: 12px; width: 340px;
    box-shadow: 0 20px 60px rgba(0,0,0,0.25); }
  h2 { margin: 0 0 20px; color: #2c3e50; font-size: 22px; text-align: center; }
  label { display: block; margin-bottom: 14px; color: #555; font-size: 13px; }
  input { width: 100%; padding: 10px 12px; margin-top: 6px; border: 1px solid #ddd;
    border-radius: 6px; font-size: 14px; outline: none; }
  input:focus { border-color: #667eea; }
  button { width: 100%; padding: 11px; background: #667eea; color: #fff; border: none;
    border-radius: 6px; font-size: 15px; font-weight: 600; cursor: pointer; }
  button:hover { background: #5568d3; }
  .error { background: #fee; color: #c00; padding: 8px; border-radius: 6px;
    margin-bottom: 14px; font-size: 13px; text-align: center; }
  .hint { margin-top: 16px; font-size: 12px; color: #999; text-align: center; }
</style>
</head>
<body>
<form class="card" method="post">
  <h2>Media Dashboard</h2>
  {% if error %}<div class="error">{{ error }}</div>{% endif %}
  <label>Username <input name="username" required autofocus></label>
  <label>Password <input name="password" type="password" required></label>
  <button type="submit">Sign in</button>
  <div class="hint">admin / admin123 · user / user123</div>
</form>
</body>
</html>
HTMLEOF

# --- dashboard.html ---
cat > "$APP_DIR/templates/dashboard.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8"><title>Media Dashboard</title>
<style>
  :root {
    --bg: #f4f6fa; --card-bg: #fff; --text: #2c3e50; --muted: #7f8c8d;
    --border: #e3e8ee; --primary: #3498db; --success: #27ae60;
    --warning: #f39c12; --danger: #e74c3c; --shadow: 0 2px 8px rgba(0,0,0,0.06);
  }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: -apple-system, "Segoe UI", Roboto, sans-serif;
    background: var(--bg); color: var(--text); }
  header { background: #fff; border-bottom: 1px solid var(--border); padding: 14px 24px;
    display: flex; align-items: center; justify-content: space-between; box-shadow: var(--shadow); }
  header h1 { margin: 0; font-size: 18px; }
  header .user { font-size: 13px; color: var(--muted); }
  header .user a { color: var(--primary); text-decoration: none; margin-left: 10px; }
  .container { max-width: 1600px; margin: 0 auto; padding: 24px; }
  .stats { display: flex; gap: 16px; margin-bottom: 24px; flex-wrap: wrap; }
  .card { background: var(--card-bg); border-radius: 10px; padding: 16px;
    box-shadow: var(--shadow); flex: 1; min-width: 260px; }
  .card h3 { margin: 0 0 10px; font-size: 13px; text-transform: uppercase;
    color: var(--muted); letter-spacing: 0.5px; }
  .bar { height: 16px; background: #eef2f7; border-radius: 8px; overflow: hidden; margin: 8px 0; }
  .bar-fill { height: 100%; transition: width 0.4s; border-radius: 8px; }
  .fill-green { background: linear-gradient(90deg,#27ae60,#2ecc71); }
  .fill-orange { background: linear-gradient(90deg,#f39c12,#f1c40f); }
  .fill-red { background: linear-gradient(90deg,#e74c3c,#c0392b); }
  .fill-blue { background: linear-gradient(90deg,#3498db,#5dade2); }
  .card .meta { font-size: 12px; color: var(--muted); margin-top: 6px; }
  .card .big { font-size: 20px; font-weight: 700; }
  .section { background: var(--card-bg); border-radius: 10px; padding: 20px;
    box-shadow: var(--shadow); margin-bottom: 20px; }
  .section h2 { margin: 0 0 14px; font-size: 16px; }
  .add-row { display: flex; gap: 10px; }
  .add-row input { flex: 1; padding: 10px 14px; border: 1px solid var(--border);
    border-radius: 6px; font-size: 14px; outline: none; }
  .add-row input:focus { border-color: var(--primary); }
  .add-row button { padding: 10px 20px; background: var(--primary); color: #fff;
    border: none; border-radius: 6px; font-weight: 600; cursor: pointer; }
  .add-row button:hover { background: #2980b9; }
  .msg { margin-top: 8px; font-size: 13px; color: var(--muted); }
  .msg.err { color: var(--danger); }
  .search-row { margin-bottom: 12px; }
  .search-row input { width: 100%; padding: 9px 14px; border: 1px solid var(--border);
    border-radius: 6px; font-size: 14px; outline: none; }
  .search-row input:focus { border-color: var(--primary); }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 10px 8px; text-align: left; border-bottom: 1px solid var(--border);
    vertical-align: middle; }
  th { font-weight: 600; color: var(--muted); text-transform: uppercase;
    font-size: 11px; letter-spacing: 0.5px; background: #fafbfc; }
  tr:hover td { background: #f8fafc; }
  code { background: #eef2f7; padding: 2px 6px; border-radius: 4px; font-size: 11px; }
  .badge { display: inline-block; padding: 3px 8px; border-radius: 10px; font-size: 11px;
    font-weight: 600; text-transform: uppercase; letter-spacing: 0.3px; }
  .badge.active { background: #d4eefc; color: #1976d2; }
  .badge.paused { background: #fff3cd; color: #b98000; }
  .badge.complete { background: #d1ecf1; color: #0c5460; }
  .badge.removed { background: #f8d7da; color: #a02834; }
  .badge.present { background: #d4edda; color: #155724; }
  .badge.uploaded { background: #d1e7dd; color: #0f5132; }
  .badge.deleted, .badge.missing, .badge.failed { background: #f8d7da; color: #721c24; }
  .badge.pending, .badge.not_started { background: #e2e3e5; color: #6c757d; }
  .badge.uploading { background: #d4eefc; color: #1976d2; }
  .progress-wrap { min-width: 90px; }
  .progress-bar { height: 8px; background: #eef2f7; border-radius: 4px; overflow: hidden; }
  .progress-bar > div { height: 100%; background: var(--primary); border-radius: 4px;
    transition: width 0.4s; }
  .progress-pct { font-size: 11px; color: var(--muted); margin-top: 2px; }
  .actions { white-space: nowrap; }
  .actions button { padding: 5px 9px; margin: 1px; font-size: 11px; border-radius: 5px;
    border: 1px solid var(--border); background: #fff; cursor: pointer; font-weight: 500; }
  .actions button:hover { background: #f0f3f7; }
  .actions button.primary { background: var(--primary); color: #fff; border-color: var(--primary); }
  .actions button.primary:hover { background: #2980b9; }
  .actions button.danger { color: var(--danger); border-color: #f5c6cb; }
  .actions button.danger:hover { background: #f8d7da; }
  .pagination { margin-top: 16px; display: flex; gap: 4px; align-items: center; flex-wrap: wrap; }
  .pagination .info { margin-right: 12px; color: var(--muted); font-size: 12px; }
  .pagination button { padding: 6px 11px; border: 1px solid var(--border);
    background: #fff; border-radius: 5px; cursor: pointer; font-size: 12px; }
  .pagination button:hover:not(:disabled) { background: #f0f3f7; }
  .pagination button.current { background: var(--primary); color: #fff; border-color: var(--primary); }
  .pagination button:disabled { opacity: 0.4; cursor: not-allowed; }
  .gofile-link { color: var(--primary); text-decoration: none; font-size: 12px;
    max-width: 180px; display: inline-block; overflow: hidden;
    text-overflow: ellipsis; white-space: nowrap; }
  .gofile-link:hover { text-decoration: underline; }
  .empty-cell { color: #bbb; font-style: italic; }
  .table-wrap { overflow-x: auto; }
</style>
</head>
<body>

<header>
  <h1>📺 Media Dashboard</h1>
  <div class="user">
    {{ current_user }} <span class="badge {{ 'active' if is_admin else 'paused' }}">{{ current_role }}</span>
    <a href="/logout">Logout</a>
  </div>
</header>

<div class="container">
  <div class="stats">
    <div class="card"><h3>🔋 Battery</h3><div id="batteryInfo">Loading…</div></div>
    <div class="card"><h3>💾 Storage</h3><div id="storageInfo">Loading…</div></div>
  </div>

  <div class="section">
    <h2>Add Download</h2>
    <div class="add-row">
      <input type="text" id="magnet" placeholder="Paste magnet link or URL…" autocomplete="off">
      <button onclick="addItem()">Add</button>
    </div>
    <div class="msg" id="addMsg"></div>
  </div>

  <div class="section">
    <h2>Downloads</h2>
    <div class="search-row">
      <input type="text" id="search" placeholder="Search by name, key, or link…" oninput="onSearch()">
    </div>
    <div class="table-wrap">
      <table>
        <thead>
          <tr>
            <th>Key</th><th>Name</th><th>Size</th><th>Speed</th>
            <th>Download</th><th>Upload</th><th>GoFile URL</th>
            <th>Added</th><th>Status</th><th>File</th><th>Actions</th>
          </tr>
        </thead>
        <tbody id="itemsBody"></tbody>
      </table>
    </div>
    <div class="pagination" id="pagination"></div>
  </div>
</div>

<script>
let currentPage = 1;
let searchTimer = null;
const IS_ADMIN = {{ 'true' if is_admin else 'false' }};

async function api(url, opts={}) {
  const r = await fetch(url, opts);
  return r.json();
}
function esc(s) {
  return String(s == null ? "" : s).replace(/[&<>"']/g, c => (
    {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]
  ));
}
function badge(text, cls) { return `<span class="badge ${cls}">${esc(text)}</span>`; }
function progressBar(pct, color) {
  pct = Math.max(0, Math.min(100, pct));
  return `<div class="progress-wrap"><div class="progress-bar"><div style="width:${pct}%;background:${color}"></div></div><div class="progress-pct">${pct.toFixed(1)}%</div></div>`;
}
function playUrl(filePath) {
  const encoded = (filePath || '').split('/').map(encodeURIComponent).join('/');
  return '/play/' + encoded;
}

async function loadSystem() {
  const data = await api('/api/system');
  const b = data.battery;
  const bEl = document.getElementById('batteryInfo');
  if (b.present) {
    const cls = b.percent <= 20 ? 'fill-red' : (b.percent <= 50 ? 'fill-orange' : 'fill-green');
    bEl.innerHTML = `<div class="big">${b.percent}%</div>
      <div class="bar"><div class="bar-fill ${cls}" style="width:${b.percent}%"></div></div>
      <div class="meta">${esc(b.status)}</div>`;
  } else {
    bEl.innerHTML = '<div class="meta">No battery detected</div>';
  }
  const s = data.storage;
  const sEl = document.getElementById('storageInfo');
  if (s.root) {
    const cls = s.root.percent >= 90 ? 'fill-red' : 'fill-blue';
    sEl.innerHTML = `<div class="big">${s.root.percent}% used</div>
      <div class="bar"><div class="bar-fill ${cls}" style="width:${s.root.percent}%"></div></div>
      <div class="meta">Root: ${s.root.used_gb} / ${s.root.total_gb} GB · Free: ${s.root.free_gb} GB</div>
      <div class="meta">Downloads: ${s.downloads_gb ?? 0} GB / 15 GB cap</div>`;
  } else {
    sEl.innerHTML = '<div class="meta">Storage unavailable</div>';
  }
}

async function loadItems() {
  const search = document.getElementById('search').value.trim();
  const data = await api(`/api/items?page=${currentPage}&search=${encodeURIComponent(search)}`);
  const tbody = document.getElementById('itemsBody');
  tbody.innerHTML = '';

  if (!data.items.length) {
    tbody.innerHTML = '<tr><td colspan="11" class="empty-cell" style="text-align:center;padding:24px;">No items yet</td></tr>';
  }

  data.items.forEach(it => {
    const sizeGB = (it.size_bytes / (1024**3)).toFixed(2);
    const speedMB = (it.download_speed_bps / (1024**2)).toFixed(2);
    const date = it.added_at ? it.added_at.slice(0,19).replace('T',' ') : '';
    const dCls = it.download_state.toLowerCase();
    const fCls = it.file_state.toLowerCase();
    const uCls = it.upload_state.toLowerCase();

    let actions = '';
    if (it.file_exists && it.file_path) {
      const url = playUrl(it.file_path);
      actions += `<button class="primary" onclick="window.open('${url}','_blank')">Play</button>`;
    }
    if (it.in_tx) {
      if (it.paused) actions += `<button onclick="resumeItem(${it.id})">Resume</button>`;
      else actions += `<button onclick="pauseItem(${it.id})">Pause</button>`;
    }
    if (it.can_resubmit) {
      actions += `<button onclick="resubmitItem(${it.id})">Resubmit</button>`;
    }
    if (IS_ADMIN) {
      if (it.in_tx) actions += `<button class="danger" onclick="removeItem(${it.id})">Remove</button>`;
      if (it.file_exists) actions += `<button class="danger" onclick="deleteFile(${it.id})">Delete File</button>`;
      actions += `<button class="danger" onclick="deleteEntry(${it.id})">Delete Entry</button>`;
    }

    const gofileCell = it.gofile_url
      ? `<a class="gofile-link" href="${esc(it.gofile_url)}" target="_blank" title="${esc(it.gofile_url)}">${esc(it.gofile_url)}</a>`
      : '<span class="empty-cell">—</span>';

    const uploadCell = it.upload_state === 'uploading'
      ? progressBar(it.upload_progress, '#3498db')
      : badge(it.upload_state.replace('_',' '), uCls);

    const tr = document.createElement('tr');
    tr.innerHTML = `
      <td><code>${esc(it.unique_key)}</code></td>
      <td>${esc(it.name)}</td>
      <td>${sizeGB} GB</td>
      <td>${speedMB} MB/s</td>
      <td>${progressBar(it.percent_done, '#27ae60')}</td>
      <td>${uploadCell}</td>
      <td>${gofileCell}</td>
      <td>${date}</td>
      <td>${badge(it.download_state, dCls)}</td>
      <td>${badge(it.file_state, fCls)}</td>
      <td class="actions">${actions || '<span class="empty-cell">—</span>'}</td>`;
    tbody.appendChild(tr);
  });

  renderPagination(data.page, data.total_pages, data.total);
}

function renderPagination(page, totalPages, total) {
  const el = document.getElementById('pagination');
  let html = `<span class="info">${total} total · Page ${page} of ${totalPages}</span>`;
  html += `<button ${page<=1?'disabled':''} onclick="gotoPage(${page-1})">« Prev</button>`;
  for (let i = Math.max(1, page-2); i <= Math.min(totalPages, page+2); i++) {
    html += `<button class="${i===page?'current':''}" onclick="gotoPage(${i})">${i}</button>`;
  }
  html += `<button ${page>=totalPages?'disabled':''} onclick="gotoPage(${page+1})">Next »</button>`;
  el.innerHTML = html;
}
function gotoPage(p) { currentPage = p; loadItems(); }
function onSearch() {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => { currentPage = 1; loadItems(); }, 300);
}
function setMsg(text, isErr) {
  const el = document.getElementById('addMsg');
  el.textContent = text;
  el.className = 'msg' + (isErr ? ' err' : '');
}
async function addItem() {
  const magnet = document.getElementById('magnet').value.trim();
  if (!magnet) return;
  const res = await api('/api/items/add', {
    method: 'POST', headers: {'Content-Type':'application/json'},
    body: JSON.stringify({magnet})
  });
  if (res.error) setMsg(res.error, true);
  else { setMsg('Added · Key: ' + res.unique_key, false); document.getElementById('magnet').value = ''; }
  currentPage = 1; loadItems();
}
async function pauseItem(id) { await api(`/api/items/${id}/pause`, {method:'POST'}); loadItems(); }
async function resumeItem(id) { await api(`/api/items/${id}/resume`, {method:'POST'}); loadItems(); }
async function removeItem(id) {
  if (!confirm('Remove torrent from Transmission? File stays on disk.')) return;
  await api(`/api/items/${id}/remove`, {method:'DELETE'}); loadItems();
}
async function deleteFile(id) {
  if (!confirm('Delete file from disk + remove torrent? GoFile link stays.')) return;
  const res = await api(`/api/items/${id}/delete-file`, {method:'POST'});
  if (res.error) alert(res.error); loadItems();
}
async function deleteEntry(id) {
  if (!confirm('Fully delete this entry (file + torrent + record)? GoFile link will be lost.')) return;
  const res = await api(`/api/items/${id}/delete-entry`, {method:'POST'});
  if (res.error) alert(res.error); loadItems();
}
async function resubmitItem(id) {
  if (!confirm('Re-download and re-upload this item?')) return;
  const res = await api(`/api/items/${id}/resubmit`, {method:'POST'});
  if (res.error) alert(res.error); loadItems();
}

loadItems();
loadSystem();
setInterval(loadItems, 5000);
setInterval(loadSystem, 10000);
</script>
</body>
</html>
HTMLEOF

cat > "$APP_DIR/templates/play.html" <<'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8"><title>{{ filename }}</title>
<style>
  body { margin: 0; background: #000; color: #fff;
    font-family: -apple-system, "Segoe UI", Roboto, sans-serif; }
  .header { padding: 12px 20px; background: #111; display: flex;
    align-items: center; justify-content: space-between; }
  .header h3 { margin: 0; font-size: 14px; font-weight: 500; }
  .header a { color: #8cf; text-decoration: none; font-size: 13px; }
  video { width: 100%; max-height: calc(100vh - 50px); display: block; }
</style>
</head>
<body>
<div class="header">
  <h3>{{ filename }}</h3>
  <a href="/">← Back to Dashboard</a>
</div>
<video controls autoplay>
  <source src="/stream/{{ filename }}" type="video/mp4">
  Your browser does not support video playback.
</video>
</body>
</html>
HTMLEOF

cat > "$APP_DIR/requirements.txt" <<'REQEOF'
flask
requests
requests_toolbelt
REQEOF

# ============================================================
# PART 3: Venv + systemd
# ============================================================
echo "=== [4/6] Installing Python dependencies ==="
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install --quiet flask requests requests_toolbelt

cat > /etc/systemd/system/transmission-dashboard.service <<EOF
[Unit]
Description=Media Dashboard
After=network.target transmission-daemon.service

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
Environment="ADMIN_PASS=admin123"
Environment="USER_PASS=user123"
Environment="DELETE_AFTER_UPLOAD=false"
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
# PART 4: Cloudflare Tunnel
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
echo "Local:  http://localhost:5000"
echo "Health: http://localhost:5000/health"
echo "Admin:  admin / admin123"
echo "User:   user  / user123"
echo "Folder: $DOWNLOAD_DIR (15 GB cap, non-video files auto-deleted)"
if [ -n "$TUNNEL_URL" ]; then
    echo "Public: $TUNNEL_URL"
else
    echo "Tunnel URL not detected yet. Check: tail -f /tmp/cloudflared.log"
fi
