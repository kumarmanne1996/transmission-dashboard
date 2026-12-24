#!/bin/bash
# ============================================================
# Transmission Dashboard — Ubuntu Setup (complete)
# Features: Transmission RPC, Flask dashboard, GoFile upload,
#           video streaming, resubmit-as-new-entry, storage cap,
#           Cloudflare quick tunnel
#
# Usage:
#   sudo bash setup-all.sh
#   sudo TARGET_USER=ubuntu bash setup-all.sh
# ============================================================
set -euo pipefail

# ------------------------------------------------------------
# OS guard — Ubuntu/Debian only
# ------------------------------------------------------------
. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) PKG_FAMILY="debian" ;;
    *) echo "This script is for Ubuntu/Debian only (detected: ${PRETTY_NAME:-unknown})." >&2; exit 1 ;;
esac

# ------------------------------------------------------------
# Resolve target login user
# ------------------------------------------------------------
if [[ -z "${TARGET_USER:-}" ]]; then
    for u in ubuntu kumar opc; do
        if id "$u" >/dev/null 2>&1; then TARGET_USER="$u"; break; fi
    done
fi
: "${TARGET_USER:?Set TARGET_USER=<login-user> (e.g. ubuntu)}"

USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
DOWNLOADS_PARENT="$USER_HOME/Downloads"
DOWNLOAD_DIR="$DOWNLOADS_PARENT/torrent_downloads"
APP_DIR="/opt/transmission-dashboard"
VENV_DIR="$APP_DIR/venv"
APP_USER="transmission-dash"
CONFIG_FILE="/etc/transmission-daemon/settings.json"
RESUME_DIR="/var/lib/transmission-daemon/.config/transmission-daemon/resume"

echo "OS:            ${PRETTY_NAME:-unknown}"
echo "Target user:   $TARGET_USER (home=$USER_HOME)"
echo "Download dir:  $DOWNLOAD_DIR"

# ------------------------------------------------------------
# [0/8] Cleanup
# ------------------------------------------------------------
echo "=== [0/8] Cleaning filesystem ==="
systemctl stop transmission-dashboard 2>/dev/null || true
systemctl stop transmission-daemon 2>/dev/null || true
systemctl stop cloudflared-quick 2>/dev/null || true

rm -rf "$APP_DIR" 2>/dev/null || true
rm -f  /tmp/cloudflared.log 2>/dev/null || true

for legacy in /var/lib/transmission-daemon/downloads \
              /var/lib/transmission-daemon/incomplete; do
    [[ -d "$legacy" ]] && rm -rf "$legacy" 2>/dev/null || true
done

mkdir -p "$DOWNLOAD_DIR"

if [[ -d "$DOWNLOADS_PARENT" ]]; then
    find "$DOWNLOADS_PARENT" -mindepth 1 -maxdepth 1 \
        ! -name "torrent_downloads" \
        -exec rm -rf {} + 2>/dev/null || true
fi

# ------------------------------------------------------------
# [1/8] Install dependencies
# ------------------------------------------------------------
echo "=== [1/8] Installing dependencies ==="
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

id -u "$TX_USER" >/dev/null 2>&1 || {
    echo "ERROR: Transmission service user '$TX_USER' does not exist." >&2
    exit 1
}

# ------------------------------------------------------------
# [2/8] Configure Transmission (safe service detection)
# ------------------------------------------------------------
echo "=== [2/8] Configuring Transmission ==="

# Detect the systemd unit without piping into grep -q (pipefail-safe).
TX_SERVICE=""
for svc in transmission-daemon transmission; do
    if systemctl cat "${svc}.service" >/dev/null 2>&1; then
        TX_SERVICE="$svc"
        break
    fi
done

if [[ -z "$TX_SERVICE" ]]; then
    echo "ERROR: No Transmission systemd unit found." >&2
    systemctl list-unit-files --no-legend --no-pager 2>/dev/null | grep -i transmission || true
    exit 1
fi
echo "Using service: $TX_SERVICE"

systemctl stop "$TX_SERVICE" 2>/dev/null || true

# First start creates settings.json if missing.
if [[ ! -f "$CONFIG_FILE" ]]; then
    systemctl start "$TX_SERVICE"
    sleep 2
    systemctl stop "$TX_SERVICE"
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: $CONFIG_FILE was not created." >&2
    systemctl status "$TX_SERVICE" --no-pager >&2 || true
    exit 1
fi

chmod 755 "$USER_HOME"

install -d -o "$TX_USER" -g "$TX_GROUP" -m 2775 "$DOWNLOAD_DIR"
chown -R "$TX_USER:$TX_GROUP" "$DOWNLOAD_DIR"
find "$DOWNLOAD_DIR" -type d -exec chmod 2775 {} \; 2>/dev/null || true
find "$DOWNLOAD_DIR" -type f -exec chmod 664  {} \; 2>/dev/null || true
chmod g+s "$DOWNLOAD_DIR"

# Rewrite resume-file download-dir entries
if [[ -d "$RESUME_DIR" ]]; then
    for f in "$RESUME_DIR"/*.resume; do
        [[ -f "$f" ]] || continue
        python3 - "$f" "$DOWNLOAD_DIR" <<'PYEOF'
import json, sys
path, dl = sys.argv[1], sys.argv[2]
try:
    with open(path) as fh: data = json.load(fh)
    data["download-dir"] = dl
    with open(path, "w") as fh: json.dump(data, fh)
except Exception: pass
PYEOF
    done
    chown -R "$TX_USER:$TX_GROUP" "$RESUME_DIR"
fi

# Update Transmission settings
python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" <<'EOF'
import json, sys
path, dl_dir = sys.argv[1], sys.argv[2]
with open(path) as f: cfg = json.load(f)

cfg.update({
    "rpc-enabled": True,
    "rpc-port": 9091,
    "rpc-authentication-required": False,
    "rpc-username": "",
    "rpc-password": "",
    "rpc-whitelist-enabled": False,
    "rpc-whitelist": "0.0.0.0",
    "rpc-host-whitelist-enabled": False,
    "rpc-host-whitelist": "*",
    "download-dir": dl_dir,
    "incomplete-dir-enabled": False,
    "umask": 0,
})

with open(path, "w") as f: json.dump(cfg, f, indent=2)
EOF

chown "$TX_USER:$TX_GROUP" "$CONFIG_FILE"
chmod 644 "$CONFIG_FILE"
chown -R "$TX_USER:$TX_GROUP" "$(dirname "$CONFIG_FILE")"

if [[ -d /etc/apparmor.d/local ]]; then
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

# Verify RPC is actually responding
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9091/transmission/rpc || true)"
echo "Transmission RPC HTTP $HTTP_CODE"

# ------------------------------------------------------------
# [3/8] Create Flask app directory
# ------------------------------------------------------------
echo "=== [3/8] Creating Flask dashboard ==="

useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" 2>/dev/null || true
mkdir -p "$APP_DIR/templates"

# ------------------------------------------------------------
# [4/8] Write app.py
# ------------------------------------------------------------
cat > "$APP_DIR/app.py" <<'PYEOF'
import os, json, uuid, sqlite3, time, threading, urllib.request, urllib.error, urllib.parse, mimetypes
from pathlib import Path
from datetime import datetime
from functools import wraps

import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import (
    Flask, render_template, request, jsonify,
    redirect, url_for, session, send_file, abort,
)

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", str(Path.home() / "Downloads" / "torrent_downloads")))
DB_PATH = Path(__file__).parent / "dashboard.db"
MAX_DOWNLOAD_SIZE_GB = int(os.environ.get("MAX_GB", "15"))
TRANSMISSION_RPC = os.environ.get("TRANSMISSION_RPC", "http://127.0.0.1:9091/transmission/rpc")
GOFILE_API = "https://upload.gofile.io/uploadFile"
VIDEO_EXTS = (".mp4", ".mkv")
DELETE_AFTER_UPLOAD = os.environ.get("DELETE_AFTER_UPLOAD", "false").lower() == "true"

USERS = {
    "admin": {"password": os.environ.get("ADMIN_PASS", "admin123"), "role": "admin"},
    "user":  {"password": os.environ.get("USER_PASS",  "user123"),  "role": "user"},
}

TRANSMISSION_STATUS_MAP = {
    0: "stopped", 1: "check wait", 2: "checking",
    3: "download wait", 4: "downloading", 5: "seed wait", 6: "seeding",
}

upload_lock = threading.Lock()

# ---------- Transmission RPC ----------
_transmission_session_id = None
_transmission_session_lock = threading.Lock()

def _get_sid():
    with _transmission_session_lock:
        return _transmission_session_id

def _set_sid(sid):
    global _transmission_session_id
    with _transmission_session_lock:
        _transmission_session_id = sid

def transmission_request(method, arguments=None, _retry=True):
    payload = {"method": method, "arguments": arguments or {}}
    data = json.dumps(payload).encode()
    req = urllib.request.Request(TRANSMISSION_RPC, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    sid = _get_sid()
    if sid:
        req.add_header("X-Transmission-Session-Id", sid)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        if e.code == 409 and _retry:
            new_sid = e.headers.get("X-Transmission-Session-Id")
            if new_sid:
                _set_sid(new_sid)
                return transmission_request(method, arguments, _retry=False)
        raise

def get_all_torrents_map():
    try:
        r = transmission_request("torrent-get", {
            "fields": ["id","name","percentDone","rateDownload","rateUpload",
                       "totalSize","status","downloadDir","eta","files"]
        })
        return {t["id"]: t for t in r.get("arguments", {}).get("torrents", [])}
    except Exception:
        return {}

def add_torrent_to_transmission(magnet):
    try:
        r = transmission_request("torrent-add", {"filename": magnet})
        a = r.get("arguments", {})
        return a.get("torrent-added") or a.get("torrent-duplicate")
    except Exception:
        return None

def remove_torrent_from_transmission(tid, delete_local=False):
    try:
        transmission_request("torrent-remove", {"ids": [tid], "delete-local-data": delete_local})
        return True
    except Exception:
        return False

def stop_torrent(tid):
    try: transmission_request("torrent-stop", {"ids": [tid]}); return True
    except Exception: return False

def start_torrent(tid):
    try: transmission_request("torrent-start", {"ids": [tid]}); return True
    except Exception: return False

def extract_magnet_name(magnet):
    try:
        if "?" in magnet:
            q = magnet.split("?", 1)[1]
            p = urllib.parse.parse_qs(q)
            if "dn" in p and p["dn"]:
                return p["dn"][0]
    except Exception:
        pass
    return None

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
    conn.commit(); conn.close()

init_db()

def update_torrent(entry_id, **fields):
    if not fields: return
    cols = ", ".join(f"{k}=?" for k in fields)
    vals = list(fields.values()) + [entry_id]
    conn = get_db()
    conn.execute(f"UPDATE torrents SET {cols} WHERE id=?", vals)
    conn.commit(); conn.close()

# ---------- Auth ----------
def login_required(f):
    @wraps(f)
    def d(*a, **k):
        if not session.get("logged_in"):
            return redirect(url_for("login"))
        return f(*a, **k)
    return d

def admin_required(f):
    @wraps(f)
    def d(*a, **k):
        if not session.get("logged_in"):
            return redirect(url_for("login"))
        if session.get("role") != "admin":
            return jsonify({"error": "Admin only"}), 403
        return f(*a, **k)
    return d

@app.context_processor
def inject_ctx():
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
                try: total += os.path.getsize(os.path.join(root, f))
                except OSError: pass
    return total

def find_video_files_for_torrent(tid):
    try:
        r = transmission_request("torrent-get", {"ids": [tid], "fields": ["files", "downloadDir"]})
        torrents = r.get("arguments", {}).get("torrents", [])
        if not torrents: return []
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
        encoder = MultipartEncoder(fields={
            "file": (file_path.name, fh, "application/octet-stream")
        })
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
            GOFILE_API, data=monitor,
            headers={"Content-Type": monitor.content_type},
            timeout=(30, 3600),
        )
        response.raise_for_status()
        data = response.json()
        if data.get("status") != "ok":
            raise RuntimeError(data.get("message", "Upload failed"))
        fd = data.get("data", {})
        link = fd.get("downloadPage") or fd.get("link")
        if not link:
            raise RuntimeError("No download URL returned")
        return {"link": link, "name": fd.get("fileName") or file_path.name}

# ---------- Workers ----------
def sync_file_paths():
    conn = get_db()
    rows = conn.execute("""
        SELECT id, transmission_id FROM torrents
        WHERE transmission_id IS NOT NULL AND file_path IS NULL AND file_deleted = 0
    """).fetchall()
    conn.close()
    if not rows: return
    live_map = get_all_torrents_map()
    for r in rows:
        t = live_map.get(r["transmission_id"])
        if not t or t.get("percentDone", 0) < 1.0:
            continue
        ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
        for f in t.get("files", []):
            name = f.get("name", "")
            if not name.lower().endswith(VIDEO_EXTS):
                continue
            full = ddir / name
            if full.is_file() and full.stat().st_size > 0:
                try:
                    rel = str(full.relative_to(DOWNLOAD_DIR))
                    update_torrent(r["id"], file_path=rel, size_bytes=full.stat().st_size)
                except ValueError:
                    pass
                break

def process_uploads():
    if not upload_lock.acquire(blocking=False):
        return
    try:
        conn = get_db()
        row = conn.execute("""
            SELECT * FROM torrents
            WHERE upload_status IN ('not_started','failed')
              AND file_deleted = 0 AND transmission_id IS NOT NULL
            ORDER BY id ASC LIMIT 1
        """).fetchone()
        conn.close()
        if not row:
            return
        live_map = get_all_torrents_map()
        t = live_map.get(row["transmission_id"])
        if not t or t.get("percentDone", 0) < 1.0:
            return
        videos = find_video_files_for_torrent(row["transmission_id"])
        if not videos:
            return
        fp = Path(videos[0])
        if fp.suffix.lower() == ".part":
            return
        try:
            rel = str(fp.relative_to(DOWNLOAD_DIR))
        except ValueError:
            rel = str(fp)
        update_torrent(
            row["id"], upload_status="uploading", upload_progress=0,
            upload_error=None, file_path=rel, size_bytes=fp.stat().st_size,
        )
        def cb(pct):
            update_torrent(row["id"], upload_progress=pct)
        try:
            result = upload_to_gofile(fp, progress_callback=cb)
            update_torrent(
                row["id"], upload_status="completed", upload_progress=100,
                gofile_url=result["link"], upload_error=None,
            )
            if DELETE_AFTER_UPLOAD:
                try: fp.unlink()
                except OSError: pass
                if row["transmission_id"]:
                    remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
                update_torrent(row["id"], torrent_removed=1, file_path=None, file_deleted=1)
        except Exception as e:
            update_torrent(
                row["id"], upload_status="failed",
                upload_error=str(e)[:500], upload_progress=0,
            )
    finally:
        upload_lock.release()

def upload_worker():
    while True:
        try: sync_file_paths()
        except Exception: pass
        try: process_uploads()
        except Exception: pass
        time.sleep(15)

threading.Thread(target=upload_worker, daemon=True).start()

# ---------- Storage cap ----------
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
    cap = MAX_DOWNLOAD_SIZE_GB * 1024 * 1024 * 1024
    if total <= cap:
        return

    files.sort(key=lambda x: x[0])
    for mtime, size, full, rel in files:
        if total <= cap:
            break
        try:
            full.unlink()
            total -= size
            print(f"[cap] deleted {rel}", flush=True)
        except OSError:
            pass

def cap_worker():
    while True:
        try: enforce_cap_once()
        except Exception: pass
        time.sleep(60)

threading.Thread(target=cap_worker, daemon=True).start()

# ---------- System info ----------
def get_storage_info():
    import shutil
    result = {}
    try:
        u = shutil.disk_usage("/")
        result["root"] = {
            "total_gb": round(u.total / 1024**3, 2),
            "used_gb": round(u.used / 1024**3, 2),
            "free_gb": round(u.free / 1024**3, 2),
            "percent": round(u.used / u.total * 100, 1),
        }
    except Exception:
        pass
    try:
        result["downloads_gb"] = round(get_folder_size(DOWNLOAD_DIR) / 1024**3, 2)
    except Exception:
        pass
    return result

# ---------- Routes ----------
@app.route("/health")
def health():
    return jsonify({"status": "healthy", "timestamp": datetime.now().isoformat()})

@app.route("/api/system")
@login_required
def api_system():
    return jsonify({"storage": get_storage_info(), "timestamp": datetime.now().isoformat()})

@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html")

@app.route("/api/items", methods=["GET"])
@login_required
def api_items():
    page = max(1, int(request.args.get("page", 1)))
    per_page = 50
    t_list = get_all_torrents_map()
    conn = get_db()
    rows = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()

    items = []
    for row in rows:
        item = dict(row)
        tid = item.get("transmission_id")
        live = t_list.get(tid) if tid else None

        item["download_progress"] = 0.0
        item["download_status"] = "not_added"
        item["download_status_code"] = -1
        item["download_rate"] = 0
        item["upload_rate"] = 0
        item["total_size"] = 0
        item["eta"] = -1
        item["can_pause"] = False
        item["can_resume"] = False
        item["has_local_file"] = False

        if item.get("file_deleted"):
            item["download_status"] = "deleted"
        elif item.get("torrent_removed"):
            item["download_status"] = "removed"
        elif not tid:
            item["download_status"] = "not_added"
        elif live:
            pct = float(live.get("percentDone", 0) or 0)
            item["download_progress"] = round(pct * 100, 1)
            sc = live.get("status", 0)
            item["download_status_code"] = sc
            item["download_status"] = TRANSMISSION_STATUS_MAP.get(sc, "unknown")
            item["download_rate"] = int(live.get("rateDownload", 0) or 0)
            item["upload_rate"] = int(live.get("rateUpload", 0) or 0)
            item["total_size"] = int(live.get("totalSize", 0) or 0)
            item["eta"] = int(live.get("eta", -1) or -1)
            item["can_pause"] = sc in (3, 4)
            item["can_resume"] = sc == 0

        fp = item.get("file_path")
        if fp and not item.get("file_deleted"):
            full = DOWNLOAD_DIR / fp
            item["has_local_file"] = full.is_file()

        items.append(item)

    total = len(items)
    total_pages = max(1, (total + per_page - 1) // per_page)
    page = min(page, total_pages)
    start = (page - 1) * per_page

    return jsonify({
        "items": items[start:start + per_page],
        "page": page,
        "per_page": per_page,
        "total": total,
        "total_pages": total_pages,
    })

@app.route("/api/items/add", methods=["POST"])
@login_required
def api_add_item():
    data = request.get_json() or {}
    magnet = data.get("magnet", "").strip()
    if not magnet:
        return jsonify({"error": "Magnet required"}), 400
    name = extract_magnet_name(magnet) or "Unnamed"
    unique_key = uuid.uuid4().hex[:16].upper()
    t = add_torrent_to_transmission(magnet)
    tid = t.get("id") if t else None
    if t and t.get("name"):
        name = t["name"]
    elif tid:
        live = get_all_torrents_map().get(tid)
        if live and live.get("name"):
            name = live["name"]
    conn = get_db()
    try:
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (unique_key, magnet, name, datetime.now().isoformat(),
             tid, session.get("username", "user")),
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
        remove_torrent_from_transmission(row["transmission_id"], delete_local=False)
    conn.execute("UPDATE torrents SET torrent_removed=1 WHERE id=?", (entry_id,))
    conn.commit(); conn.close()
    return jsonify({"success": True})

@app.route("/api/items/<int:entry_id>/resubmit", methods=["POST"])
@login_required
def api_resubmit(entry_id):
    """Create a NEW entry for the same magnet, preserving the old entry."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close()
        return jsonify({"error": "Not found"}), 404
    magnet = row["magnet"]
    base_name = row["name"] or extract_magnet_name(magnet) or "Unnamed"
    t = add_torrent_to_transmission(magnet)
    tid = t.get("id") if t else None
    new_name = (t.get("name") if t else None) or base_name
    new_key = uuid.uuid4().hex[:16].upper()
    try:
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (new_key, magnet, new_name, datetime.now().isoformat(),
             tid, session.get("username", "user")),
        )
        conn.commit()
        new_id = conn.execute("SELECT last_insert_rowid()").fetchone()[0]
    except sqlite3.IntegrityError:
        conn.close()
        return jsonify({"error": "Could not create duplicate entry"}), 400
    conn.close()
    return jsonify({"success": True, "new_entry_id": new_id, "name": new_name})

# ---------- Video streaming & download ----------
@app.route("/stream/<int:entry_id>")
@login_required
def stream_video(entry_id):
    """Stream video inline with Range support for the browser player."""
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["file_path"]:
        abort(404)
    full = DOWNLOAD_DIR / row["file_path"]
    if not full.is_file():
        abort(404)
    mime, _ = mimetypes.guess_type(str(full))
    if not mime:
        ext = full.suffix.lower()
        if ext == ".mp4":
            mime = "video/mp4"
        elif ext == ".mkv":
            mime = "video/x-matroska"
        else:
            mime = "application/octet-stream"
    return send_file(str(full), mimetype=mime, conditional=True)

@app.route("/download/<int:entry_id>")
@login_required
def download_video(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["file_path"]:
        abort(404)
    full = DOWNLOAD_DIR / row["file_path"]
    if not full.is_file():
        abort(404)
    return send_file(str(full), as_attachment=True, download_name=full.name)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# Patch env-driven placeholders
python3 - "$APP_DIR/app.py" "$DOWNLOAD_DIR" <<'PYEOF'
import sys
app_path, dl_dir = sys.argv[1], sys.argv[2]
with open(app_path) as f:
    content = f.read()
content = content.replace(
    'DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", str(Path.home() / "Downloads" / "torrent_downloads")))',
    f'DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", {dl_dir!r}))'
)
with open(app_path, "w") as f:
    f.write(content)
PYEOF

# ------------------------------------------------------------
# [5/8] Write HTML templates
# ------------------------------------------------------------
cat > "$APP_DIR/templates/login.html" <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Login — Transmission Dashboard</title>
<style>
  body { font-family: system-ui, sans-serif; background:#111; color:#eee;
         display:flex; align-items:center; justify-content:center; height:100vh; margin:0; }
  .card { background:#1c1c1c; padding:32px; border-radius:12px; width:320px; }
  h1 { margin:0 0 20px; font-size:20px; }
  input { width:100%; padding:10px; margin-bottom:12px; background:#222; color:#eee;
          border:1px solid #333; border-radius:6px; box-sizing:border-box; }
  button { width:100%; padding:10px; background:#2563eb; color:#fff; border:none;
           border-radius:6px; font-size:15px; cursor:pointer; }
  .err { color:#f87171; margin-bottom:12px; font-size:13px; }
</style>
</head>
<body>
<div class="card">
  <h1>Transmission Dashboard</h1>
  {% if error %}<div class="err">{{ error }}</div>{% endif %}
  <form method="post">
    <input name="username" placeholder="Username" autocomplete="username" required>
    <input name="password" type="password" placeholder="Password" autocomplete="current-password" required>
    <button type="submit">Login</button>
  </form>
</div>
</body>
</html>
HTML

cat > "$APP_DIR/templates/dashboard.html" <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Transmission Dashboard</title>
<style>
  * { box-sizing:border-box; }
  body { font-family: system-ui, sans-serif; margin:0; padding:20px;
         background:#111; color:#eee; }
  h1 { margin-top:0; }
  .topbar { display:flex; justify-content:space-between; align-items:center; margin-bottom:16px; }
  .stats { display:flex; gap:14px; flex-wrap:wrap; margin-bottom:16px; }
  .stat { background:#1c1c1c; padding:12px 18px; border-radius:8px; min-width:130px; }
  .stat .label { font-size:12px; color:#aaa; }
  .stat .value { font-size:20px; font-weight:600; }
  .add-form { display:flex; gap:8px; margin-bottom:16px; }
  .add-form input { flex:1; padding:9px; background:#222; color:#eee;
                    border:1px solid #333; border-radius:6px; }
  .add-form button { padding:9px 18px; }
  button { background:#333; color:#eee; border:1px solid #444; padding:5px 9px;
           border-radius:5px; cursor:pointer; font-size:12px; }
  button:hover { background:#444; }
  button.primary { background:#2563eb; border-color:#2563eb; }
  button.danger  { background:#b91c1c; border-color:#b91c1c; }
  table { width:100%; border-collapse:collapse; background:#181818;
          border-radius:8px; overflow:hidden; }
  th, td { padding:8px 10px; text-align:left; border-bottom:1px solid #2a2a2a; font-size:13px; }
  th { background:#222; font-weight:500; position:sticky; top:0; }
  .bar { height:8px; background:#333; border-radius:4px; overflow:hidden; min-width:80px; }
  .bar > div { height:100%; background:#4ade80; }
  .status { padding:2px 6px; border-radius:4px; font-size:11px; }
  .st-stopped { background:#444; }
  .st-downloading { background:#2563eb; }
  .st-seeding { background:#16a34a; }
  .st-unknown { background:#ca8a04; }
  .st-deleted, .st-removed { background:#dc2626; }
  .modal-backdrop { display:none; position:fixed; inset:0; background:rgba(0,0,0,.8);
                    align-items:center; justify-content:center; z-index:100; }
  .modal-backdrop.open { display:flex; }
  .modal { background:#1c1c1c; border-radius:10px; padding:16px; width:min(900px,95vw);
           max-height:90vh; display:flex; flex-direction:column; gap:10px; }
  .modal video { width:100%; max-height:70vh; background:#000; border-radius:6px; }
  .modal .close { align-self:flex-end; }
  .pagination { display:flex; gap:8px; align-items:center; margin-top:12px; }
  .pagination button { padding:6px 12px; }
</style>
</head>
<body>
<div class="topbar">
  <h1>Transmission Dashboard</h1>
  <div>
    <span style="margin-right:10px;">{{ current_user }} ({{ current_role }})</span>
    <a href="/logout" style="color:#93c5fd;">Logout</a>
  </div>
</div>

<div class="stats" id="stats"></div>

<form class="add-form" onsubmit="addTorrent(event)">
  <input id="addUrl" placeholder="Magnet link or .torrent URL" />
  <button type="submit" class="primary">Add Torrent</button>
</form>

<table>
  <thead>
    <tr>
      <th>Name</th><th>Status</th><th>Progress</th>
      <th>Size</th><th>Down</th><th>Up</th><th>Actions</th>
    </tr>
  </thead>
  <tbody id="list"></tbody>
</table>

<div class="pagination" id="pagination"></div>

<!-- Video modal -->
<div class="modal-backdrop" id="videoModal">
  <div class="modal">
    <button class="close" onclick="closeVideo()">✕ Close</button>
    <div id="videoTitle" style="font-weight:600;"></div>
    <video id="videoPlayer" controls preload="metadata"></video>
    <div>
      <a id="downloadLink" href="#" style="color:#93c5fd;">Download file</a>
    </div>
  </div>
</div>

<script>
const STATUS_LABELS = {
  "stopped":"Stopped", "downloading":"Downloading", "seeding":"Seeding",
  "checking":"Checking", "unknown":"Unknown", "deleted":"Deleted",
  "removed":"Removed", "not_added":"Not added",
};

function fmtBytes(n){
  if(!n) return "0 B";
  const u=["B","KB","MB","GB","TB"]; let i=0;
  while(n>=1024 && i<u.length-1){ n/=1024; i++; }
  return n.toFixed(2)+" "+u[i];
}
function fmtSpeed(n){ return fmtBytes(n||0)+"/s"; }
function fmtEta(s){
  if(!s || s < 0) return "-";
  if(s < 60) return s+"s";
  if(s < 3600) return Math.floor(s/60)+"m";
  if(s < 86400) return Math.floor(s/3600)+"h "+Math.floor((s%3600)/60)+"m";
  return Math.floor(s/86400)+"d "+Math.floor((s%86400)/3600)+"h";
}

async function refreshStats(){
  try{
    const r = await fetch("/api/system").then(r=>r.json());
    const s = r.storage || {};
    const root = s.root || {};
    document.getElementById("stats").innerHTML = `
      <div class="stat"><div class="label">Disk used</div>
        <div class="value">${root.used_gb||"?"} / ${root.total_gb||"?"} GB</div></div>
      <div class="stat"><div class="label">Disk %</div>
        <div class="value">${root.percent||"?"}%</div></div>
      <div class="stat"><div class="label">Downloads</div>
        <div class="value">${s.downloads_gb||"?"} GB</div></div>
    `;
  }catch(e){ console.error(e); }
}

let currentPage = 1;
let totalPages = 1;

async function refreshTorrents(page){
  if(page) currentPage = page;
  try{
    const r = await fetch(`/api/items?page=${currentPage}`).then(r=>r.json());
    totalPages = r.total_pages || 1;
    const rows = r.items.map(t=>{
      const pct = t.download_progress || 0;
      const st  = t.download_status || "unknown";
      const canPause  = t.can_pause;
      const canResume = t.can_resume;
      const hasFile   = t.has_local_file;
      const name = t.name || "Unnamed";
      return `<tr>
        <td>${escapeHtml(name)}</td>
        <td><span class="status st-${st}">${STATUS_LABELS[st]||st}</span></td>
        <td><div class="bar"><div style="width:${pct}%"></div></div> ${pct.toFixed(1)}%</td>
        <td>${fmtBytes(t.total_size)}</td>
        <td>${fmtSpeed(t.download_rate)}</td>
        <td>${fmtSpeed(t.upload_rate)}</td>
        <td>
          ${canPause ? `<button onclick="act('pause',${t.id})">⏸ Pause</button>` : ""}
          ${canResume ? `<button onclick="act('resume',${t.id})">▶ Resume</button>` : ""}
          ${hasFile ? `<button class="primary" onclick="playVideo(${t.id})">▶ Play</button>` : ""}
          ${hasFile ? `<a href="/download/${t.id}" style="margin-left:4px;color:#93c5fd;">⬇</a>` : ""}
          <button onclick="act('resubmit',${t.id})">↻ Resubmit</button>
          <button class="danger" onclick="act('remove',${t.id})">✕</button>
        </td>
      </tr>`;
    }).join("");
    document.getElementById("list").innerHTML =
      rows || '<tr><td colspan="7">No torrents</td></tr>';
    renderPagination();
  }catch(e){ console.error(e); }
}

function renderPagination(){
  const el = document.getElementById("pagination");
  if(totalPages <= 1){ el.innerHTML = ""; return; }
  el.innerHTML = `
    <button ${currentPage<=1?"disabled":""} onclick="refreshTorrents(${currentPage-1})">← Prev</button>
    <span>Page ${currentPage} / ${totalPages}</span>
    <button ${currentPage>=totalPages?"disabled":""} onclick="refreshTorrents(${currentPage+1})">Next →</button>
  `;
}

async function act(action, id){
  let method = "POST";
  let url = `/api/items/${id}/${action}`;
  if(action === "remove") method = "DELETE";
  const r = await fetch(url, {method}).then(r=>r.json());
  if(!r.success && r.error) alert(r.error);
  refreshTorrents();
}

async function addTorrent(e){
  e.preventDefault();
  const url = document.getElementById("addUrl").value.trim();
  if(!url) return;
  const r = await fetch("/api/items/add", {
    method:"POST",
    headers:{"Content-Type":"application/json"},
    body: JSON.stringify({magnet:url})
  }).then(r=>r.json());
  if(r.error) alert(r.error);
  else { document.getElementById("addUrl").value=""; refreshTorrents(1); }
}

/* ---------- Video player ---------- */
function playVideo(entryId){
  const video = document.getElementById("videoPlayer");
  video.src = `/stream/${entryId}`;
  document.getElementById("downloadLink").href = `/download/${entryId}`;
  document.getElementById("videoModal").classList.add("open");
  video.play().catch(()=>{});
}

function closeVideo(){
  const video = document.getElementById("videoPlayer");
  video.pause();
  video.removeAttribute("src");
  video.load();
  document.getElementById("videoModal").classList.remove("open");
}

function escapeHtml(s){
  return s.replace(/[&<>"']/g, c => ({
    "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"
  }[c]));
}

refreshStats();
refreshTorrents(1);
setInterval(refreshStats, 15000);
setInterval(()=>refreshTorrents(), 3000);
</script>
</body>
</html>
HTML

chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# Python venv + deps
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --upgrade pip >/dev/null
"$VENV_DIR/bin/pip" install flask requests requests-toolbelt >/dev/null
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# ------------------------------------------------------------
# [6/8] Flask systemd unit
# ------------------------------------------------------------
echo "=== [6/8] Creating Flask service ==="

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
Environment="TRANSMISSION_RPC=http://127.0.0.1:9091/transmission/rpc"
Environment="MAX_GB=15"
Environment="DELETE_AFTER_UPLOAD=false"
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
# [7/8] Install cloudflared
# ------------------------------------------------------------
echo "=== [7/8] Installing cloudflared ==="
if ! command -v cloudflared >/dev/null 2>&1; then
    mkdir -p /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
        -o /usr/share/keyrings/cloudflare-main.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
        > /etc/apt/sources.list.d/cloudflared.list
    apt-get update
    apt-get install -y cloudflared
fi
cloudflared --version

# ------------------------------------------------------------
# [8/8] Start cloudflared quick tunnel
# ------------------------------------------------------------
echo "=== [8/8] Starting Cloudflare quick tunnel ==="
pkill -f "cloudflared tunnel --url" 2>/dev/null || true
systemctl stop cloudflared-quick 2>/dev/null || true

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

PUBLIC_URL=""
for i in $(seq 1 20); do
    PUBLIC_URL="$(grep -Eo 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' \
                   /tmp/cloudflared.log 2>/dev/null | tail -n1 || true)"
    [[ -n "$PUBLIC_URL" ]] && break
    sleep 1
done

# ------------------------------------------------------------
# Firewall (ufw if present)
# ------------------------------------------------------------
if command -v ufw >/dev/null 2>&1; then
    ufw allow 9091/tcp >/dev/null 2>&1 || true
    ufw allow 5000/tcp >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------
echo
echo "============================================================"
echo " Setup complete"
echo "============================================================"
echo " OS:             ${PRETTY_NAME:-unknown}"
echo " Target user:    $TARGET_USER"
echo " Download dir:   $DOWNLOAD_DIR"
echo " Transmission:   http://127.0.0.1:9091  ($TX_SERVICE)"
echo " Dashboard:      http://127.0.0.1:5000  (transmission-dashboard)"
if [[ -n "$PUBLIC_URL" ]]; then
    echo " Public URL:     $PUBLIC_URL"
else
    echo " Public URL:     (not captured yet — check /tmp/cloudflared.log)"
fi
echo
echo " Default logins:  admin / admin123   |   user / user123"
echo
echo " Useful commands:"
echo "   systemctl status $TX_SERVICE"
echo "   systemctl status transmission-dashboard"
echo "   systemctl status cloudflared-quick"
echo "   tail -f /tmp/cloudflared.log"
echo "============================================================"
