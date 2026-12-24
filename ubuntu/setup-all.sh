#!/bin/bash
# ============================================================
# Transmission Dashboard — Ubuntu Setup (complete)
# Features: RPC, Flask dashboard, GoFile upload, optimised
#           video streaming, resubmit, storage cap, RBAC,
#           live metadata bar, Cloudflare quick tunnel
#
# Usage:
#   sudo bash setup-all.sh
#   sudo TARGET_USER=ubuntu bash setup-all.sh
# ============================================================
set -euo pipefail

. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) ;;
    *) echo "This script is for Ubuntu/Debian only (detected: ${PRETTY_NAME:-unknown})." >&2; exit 1 ;;
esac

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
systemctl stop transmission-daemon   2>/dev/null || true
systemctl stop cloudflared-quick     2>/dev/null || true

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
# [2/8] Configure Transmission (pipefail-safe detection)
# ------------------------------------------------------------
echo "=== [2/8] Configuring Transmission ==="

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
echo "Transmission RPC HTTP $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9091/transmission/rpc || true)"

# ------------------------------------------------------------
# [3/8] Flask skeleton
# ------------------------------------------------------------
echo "=== [3/8] Creating Flask dashboard ==="
useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" 2>/dev/null || true
mkdir -p "$APP_DIR/templates"

# ------------------------------------------------------------
# [4/8] app.py
# ------------------------------------------------------------
cat > "$APP_DIR/app.py" <<'PYEOF'
import os, json, uuid, sqlite3, time, threading, urllib.request, urllib.error
import urllib.parse, mimetypes, subprocess
from pathlib import Path
from datetime import datetime
from functools import wraps

import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import (
    Flask, render_template, request, jsonify,
    redirect, url_for, session, send_file, abort, Response,
)

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", "__DOWNLOAD_DIR__"))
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

# ---------------- Transmission RPC ----------------
_transmission_sid = None
_transmission_lock = threading.Lock()

def _get_sid():
    with _transmission_lock: return _transmission_sid

def _set_sid(s):
    global _transmission_sid
    with _transmission_lock: _transmission_sid = s

def transmission_request(method, arguments=None, _retry=True):
    payload = {"method": method, "arguments": arguments or {}}
    data = json.dumps(payload).encode()
    req = urllib.request.Request(TRANSMISSION_RPC, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    sid = _get_sid()
    if sid: req.add_header("X-Transmission-Session-Id", sid)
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

def remove_torrent(tid, delete_local=False):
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
            if p.get("dn"): return p["dn"][0]
    except Exception: pass
    return None

# ---------------- Database ----------------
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

# ---------------- Auth / RBAC ----------------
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

# ---------------- Helpers ----------------
def get_folder_size_fast(path):
    try:
        out = subprocess.check_output(["du", "-sb", str(path)], timeout=15)
        return int(out.split()[0])
    except Exception:
        return 0

def find_video_files_for_torrent(tid):
    try:
        r = transmission_request("torrent-get", {"ids": [tid], "fields": ["files","downloadDir"]})
        ts = r.get("arguments", {}).get("torrents", [])
        if not ts: return []
        t = ts[0]
        ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
        videos = []
        for f in t.get("files", []):
            name = f.get("name", "")
            if not name.lower().endswith(VIDEO_EXTS): continue
            full = ddir / name
            if full.is_file() and full.stat().st_size > 0:
                videos.append((full.stat().st_size, str(full)))
        videos.sort(reverse=True)
        return [v[1] for v in videos]
    except Exception:
        return []

def find_file_by_name(name):
    """Search DOWNLOAD_DIR for an existing file matching the torrent name."""
    if not name or not DOWNLOAD_DIR.is_dir():
        return None
    lname = name.lower()
    base = lname.rsplit(".", 1)[0] if "." in lname else lname
    candidates = []
    for p in DOWNLOAD_DIR.rglob("*"):
        if not p.is_file(): continue
        pn = p.name.lower()
        if pn == lname:
            return p
        if pn.rsplit(".", 1)[0] == base:
            candidates.append(p)
    return candidates[0] if candidates else None

def safe_unlink(path: Path):
    try:
        if path.is_file():
            path.unlink()
            return True
    except OSError:
        pass
    return False

# ---------------- GoFile upload ----------------
def upload_to_gofile(file_path, progress_callback=None):
    file_path = Path(file_path)
    last = -1
    with open(file_path, "rb") as fh:
        encoder = MultipartEncoder(fields={
            "file": (file_path.name, fh, "application/octet-stream")
        })
        def progress(mon):
            nonlocal last
            if mon.len:
                pct = min(99, int(mon.bytes_read / mon.len * 100))
                if pct != last:
                    last = pct
                    if progress_callback: progress_callback(pct)
        monitor = MultipartEncoderMonitor(encoder, progress)
        resp = requests.post(
            GOFILE_API, data=monitor,
            headers={"Content-Type": monitor.content_type},
            timeout=(30, 3600),
        )
        resp.raise_for_status()
        data = resp.json()
        if data.get("status") != "ok":
            raise RuntimeError(data.get("message", "Upload failed"))
        fd = data.get("data", {})
        link = fd.get("downloadPage") or fd.get("link")
        if not link: raise RuntimeError("No download URL returned")
        return {"link": link, "name": fd.get("fileName") or file_path.name}

# ---------------- Workers ----------------
def sync_file_paths():
    conn = get_db()
    rows = conn.execute("""
        SELECT id, transmission_id FROM torrents
        WHERE transmission_id IS NOT NULL AND file_path IS NULL AND file_deleted = 0
    """).fetchall()
    conn.close()
    if not rows: return
    live = get_all_torrents_map()
    for r in rows:
        t = live.get(r["transmission_id"])
        if not t or t.get("percentDone", 0) < 1.0: continue
        ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
        for f in t.get("files", []):
            name = f.get("name", "")
            if not name.lower().endswith(VIDEO_EXTS): continue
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
              AND file_deleted = 0
              AND (transmission_id IS NOT NULL OR file_path IS NOT NULL)
            ORDER BY id ASC LIMIT 1
        """).fetchone()
        conn.close()
        if not row: return

        # Determine the file to upload
        fp = None
        if row["file_path"]:
            candidate = DOWNLOAD_DIR / row["file_path"]
            if candidate.is_file():
                fp = candidate
            else:
                update_torrent(row["id"], upload_status="failed",
                               upload_error="File missing", upload_progress=0)
                return
        elif row["transmission_id"]:
            live = get_all_torrents_map().get(row["transmission_id"])
            if not live or live.get("percentDone", 0) < 1.0: return
            videos = find_video_files_for_torrent(row["transmission_id"])
            if not videos: return
            fp = Path(videos[0])
            try:
                rel = str(fp.relative_to(DOWNLOAD_DIR))
            except ValueError:
                rel = str(fp)
            update_torrent(row["id"], file_path=rel, size_bytes=fp.stat().st_size)

        if not fp or not fp.is_file(): return

        update_torrent(row["id"], upload_status="uploading",
                       upload_progress=0, upload_error=None)
        def cb(pct): update_torrent(row["id"], upload_progress=pct)
        try:
            result = upload_to_gofile(fp, progress_callback=cb)
            update_torrent(row["id"], upload_status="completed",
                           upload_progress=100, gofile_url=result["link"])
            if DELETE_AFTER_UPLOAD:
                safe_unlink(fp)
                if row["transmission_id"]:
                    remove_torrent(row["transmission_id"], delete_local=False)
                update_torrent(row["id"], torrent_removed=1,
                               file_path=None, file_deleted=1)
        except Exception as e:
            update_torrent(row["id"], upload_status="failed",
                           upload_error=str(e)[:500], upload_progress=0)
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

def enforce_cap_once():
    if not DOWNLOAD_DIR.is_dir(): return
    conn = get_db()
    uploading_rows = conn.execute(
        "SELECT file_path FROM torrents WHERE upload_status='uploading' AND file_path IS NOT NULL"
    ).fetchall()
    uploading = {r["file_path"] for r in uploading_rows}
    conn.close()

    files = []
    for root, dirs, fnames in os.walk(DOWNLOAD_DIR):
        for fn in fnames:
            full = Path(root) / fn
            try:
                st = full.stat()
                rel = str(full.relative_to(DOWNLOAD_DIR))
                if rel in uploading: continue
                files.append((st.st_mtime, st.st_size, full, rel))
            except (OSError, ValueError): pass

    total = sum(f[1] for f in files)
    cap = MAX_DOWNLOAD_SIZE_GB * 1024 * 1024 * 1024
    if total <= cap: return
    files.sort(key=lambda x: x[0])
    for _, size, full, rel in files:
        if total <= cap: break
        try:
            full.unlink()
            total -= size
            print(f"[cap] deleted {rel}", flush=True)
        except OSError: pass

def cap_worker():
    while True:
        try: enforce_cap_once()
        except Exception: pass
        time.sleep(60)

threading.Thread(target=cap_worker, daemon=True).start()

# ---------------- Metadata ----------------
def get_metadata():
    import shutil
    disk = shutil.disk_usage("/")
    meta = {
        "disk": {
            "total_gb": round(disk.total / 1024**3, 2),
            "used_gb":  round(disk.used  / 1024**3, 2),
            "free_gb":  round(disk.free  / 1024**3, 2),
            "percent":  round(disk.used / disk.total * 100, 1),
        },
        "downloads_gb": round(get_folder_size_fast(DOWNLOAD_DIR) / 1024**3, 2),
        "download_speed": 0,
        "upload_speed":   0,
        "active_torrents": 0,
        "ram": {},
        "cpu": {},
    }
    try:
        live = get_all_torrents_map()
        for t in live.values():
            meta["download_speed"] += int(t.get("rateDownload", 0) or 0)
            meta["upload_speed"]   += int(t.get("rateUpload",   0) or 0)
            if t.get("status") in (3, 4, 6):
                meta["active_torrents"] += 1
    except Exception: pass

    try:
        import psutil
        m = psutil.virtual_memory()
        meta["ram"] = {
            "total_gb": round(m.total / 1024**3, 2),
            "used_gb":  round(m.used  / 1024**3, 2),
            "percent":  m.percent,
        }
        meta["cpu"] = {
            "percent": psutil.cpu_percent(interval=0.1),
            "load_1m": round(os.getloadavg()[0], 2),
        }
    except Exception:
        try:
            with open("/proc/meminfo") as f:
                mem = {}
                for line in f:
                    parts = line.split()
                    if len(parts) >= 2: mem[parts[0].rstrip(":")] = int(parts[1])
            total = mem.get("MemTotal", 0)
            avail = mem.get("MemAvailable", mem.get("MemFree", 0))
            used = total - avail
            meta["ram"] = {
                "total_gb": round(total / 1024**2, 2),
                "used_gb":  round(used  / 1024**2, 2),
                "percent":  round(used / total * 100, 1) if total else 0,
            }
        except Exception: pass
    return meta

# ---------------- Routes ----------------
@app.route("/health")
def health():
    return jsonify({"status": "healthy", "timestamp": datetime.now().isoformat()})

@app.route("/api/metadata")
@login_required
def api_metadata():
    return jsonify(get_metadata())

@app.route("/")
@login_required
def dashboard():
    return render_template("dashboard.html")

@app.route("/api/items")
@login_required
def api_items():
    page = max(1, int(request.args.get("page", 1)))
    per_page = 50
    live = get_all_torrents_map()
    conn = get_db()
    rows = conn.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    conn.close()

    items = []
    for row in rows:
        item = dict(row)
        tid = item.get("transmission_id")
        lt = live.get(tid) if tid else None

        item["download_progress"] = 0.0
        item["download_status"] = "not_added"
        item["download_status_code"] = -1
        item["download_rate"] = 0
        item["upload_rate"] = 0
        item["total_size"] = item.get("size_bytes", 0) or 0
        item["eta"] = -1
        item["can_pause"] = False
        item["can_resume"] = False
        item["has_local_file"] = False

        if item.get("file_deleted") and item.get("torrent_removed"):
            item["download_status"] = "cancelled"
        elif item.get("file_deleted"):
            item["download_status"] = "file_deleted"
        elif item.get("torrent_removed"):
            item["download_status"] = "torrent_removed"
        elif not tid:
            item["download_status"] = "not_added"
        elif lt:
            pct = float(lt.get("percentDone", 0) or 0)
            item["download_progress"] = round(pct * 100, 1)
            sc = lt.get("status", 0)
            item["download_status_code"] = sc
            item["download_status"] = TRANSMISSION_STATUS_MAP.get(sc, "unknown")
            item["download_rate"] = int(lt.get("rateDownload", 0) or 0)
            item["upload_rate"]   = int(lt.get("rateUpload",   0) or 0)
            item["total_size"]    = int(lt.get("totalSize", 0) or 0)
            item["eta"] = int(lt.get("eta", -1) or -1)
            item["can_pause"]  = sc in (3, 4)
            item["can_resume"] = sc == 0
        else:
            item["download_status"] = "not_found"

        fp = item.get("file_path")
        if fp and not item.get("file_deleted"):
            item["has_local_file"] = (DOWNLOAD_DIR / fp).is_file()

        items.append(item)

    total = len(items)
    total_pages = max(1, (total + per_page - 1) // per_page)
    page = min(page, total_pages)
    start = (page - 1) * per_page
    return jsonify({
        "items": items[start:start + per_page],
        "page": page, "per_page": per_page,
        "total": total, "total_pages": total_pages,
    })

@app.route("/api/items/add", methods=["POST"])
@admin_required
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
        if live and live.get("name"): name = live["name"]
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
        conn.close(); return jsonify({"error": "Already exists"}), 400
    conn.close()
    return jsonify({"success": True, "unique_key": unique_key, "name": name})

@app.route("/api/items/<int:entry_id>/pause", methods=["POST"])
@admin_required
def api_pause(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    return jsonify({"success": stop_torrent(row["transmission_id"])})

@app.route("/api/items/<int:entry_id>/resume", methods=["POST"])
@admin_required
def api_resume(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["transmission_id"]:
        return jsonify({"error": "Not found"}), 404
    return jsonify({"success": start_torrent(row["transmission_id"])})

# ---- User + admin: cancel download (remove torrent + delete part file) ----
@app.route("/api/items/<int:entry_id>/cancel", methods=["POST"])
@login_required
def api_cancel(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close(); return jsonify({"error": "Not found"}), 404

    if row["transmission_id"]:
        remove_torrent(row["transmission_id"], delete_local=True)

    file_deleted = False
    if row["file_path"]:
        file_deleted = safe_unlink(DOWNLOAD_DIR / row["file_path"])

    conn.execute(
        "UPDATE torrents SET torrent_removed=1, file_deleted=1, file_path=NULL WHERE id=?",
        (entry_id,),
    )
    conn.commit(); conn.close()
    return jsonify({"success": True, "file_deleted": file_deleted})

# ---- Admin: delete torrent only (keep file, keep entry) ----
@app.route("/api/items/<int:entry_id>/delete-torrent", methods=["DELETE"])
@admin_required
def api_delete_torrent(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close(); return jsonify({"error": "Not found"}), 404
    ok = True
    if row["transmission_id"]:
        ok = remove_torrent(row["transmission_id"], delete_local=False)
    conn.execute("UPDATE torrents SET torrent_removed=1 WHERE id=?", (entry_id,))
    conn.commit(); conn.close()
    return jsonify({"success": ok})

# ---- Admin: delete file only (keep entry, pause torrent) ----
@app.route("/api/items/<int:entry_id>/delete-file", methods=["DELETE"])
@admin_required
def api_delete_file(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close(); return jsonify({"error": "Not found"}), 404
    was_present = False
    if row["file_path"]:
        was_present = safe_unlink(DOWNLOAD_DIR / row["file_path"])
    # Pause the torrent so it doesn't error out immediately
    if row["transmission_id"]:
        stop_torrent(row["transmission_id"])
    conn.execute(
        "UPDATE torrents SET file_deleted=1, file_path=NULL, size_bytes=0 WHERE id=?",
        (entry_id,),
    )
    conn.commit(); conn.close()
    return jsonify({"success": True, "was_present": was_present})

# ---- Admin: delete SQL entry (full cleanup) ----
@app.route("/api/items/<int:entry_id>/delete-entry", methods=["DELETE"])
@admin_required
def api_delete_entry(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close(); return jsonify({"error": "Not found"}), 404

    if row["transmission_id"]:
        remove_torrent(row["transmission_id"], delete_local=False)
    if row["file_path"]:
        safe_unlink(DOWNLOAD_DIR / row["file_path"])

    conn.execute("DELETE FROM torrents WHERE id=?", (entry_id,))
    conn.commit(); conn.close()
    return jsonify({"success": True})

# ---- Admin: resubmit with file-reuse optimisation ----
@app.route("/api/items/<int:entry_id>/resubmit", methods=["POST"])
@admin_required
def api_resubmit(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    if not row:
        conn.close(); return jsonify({"error": "Not found"}), 404

    magnet = row["magnet"]
    name   = row["name"] or extract_magnet_name(magnet) or "Unnamed"

    # 1) Try to reuse an existing file in DOWNLOAD_DIR
    existing = None
    if row["file_path"]:
        candidate = DOWNLOAD_DIR / row["file_path"]
        if candidate.is_file():
            existing = candidate
    if not existing:
        existing = find_file_by_name(name)

    new_key = uuid.uuid4().hex[:16].upper()
    reused = False

    if existing:
        # Reuse the local file: no torrent needed, just re-upload
        try:
            rel = str(existing.relative_to(DOWNLOAD_DIR))
        except ValueError:
            rel = str(existing)
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, "
            "transmission_id, file_path, size_bytes, added_by) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (new_key, magnet, name, datetime.now().isoformat(),
             None, rel, existing.stat().st_size,
             session.get("username", "user")),
        )
        reused = True
    else:
        # Re-add to Transmission: torrent re-downloads, worker uploads on completion
        t = add_torrent_to_transmission(magnet)
        tid = t.get("id") if t else None
        new_name = (t.get("name") if t else None) or name
        conn.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, "
            "transmission_id, added_by) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (new_key, magnet, new_name, datetime.now().isoformat(),
             tid, session.get("username", "user")),
        )
        name = new_name

    try:
        conn.commit()
        new_id = conn.execute("SELECT last_insert_rowid()").fetchone()[0]
    except sqlite3.IntegrityError:
        conn.close(); return jsonify({"error": "Insert failed"}), 400
    conn.close()
    return jsonify({
        "success": True,
        "new_entry_id": new_id,
        "reused_file": reused,
        "name": name,
    })

# ---------------- Video streaming ----------------
def _mime_for(path: Path):
    mime, _ = mimetypes.guess_type(str(path))
    if mime: return mime
    ext = path.suffix.lower()
    return {".mp4": "video/mp4", ".mkv": "video/x-matroska"}.get(ext, "application/octet-stream")

def stream_optimized(file_path: Path, mime: str):
    """Range-aware chunked streaming."""
    size = file_path.stat().st_size
    range_header = request.headers.get("Range")
    start, end, status = 0, size - 1, 200

    if range_header:
        try:
            br = range_header.replace("bytes=", "").split("-")
            if br[0]: start = int(br[0])
            if len(br) > 1 and br[1]: end = int(br[1])
            if start > end or start >= size:
                return Response(status=416, headers={"Content-Range": f"bytes */{size}"})
            end = min(end, size - 1)
            status = 206
        except ValueError:
            pass

    length = end - start + 1
    chunk = 1024 * 1024

    def gen():
        with open(file_path, "rb") as f:
            f.seek(start)
            remaining = length
            while remaining > 0:
                buf = f.read(min(chunk, remaining))
                if not buf: break
                remaining -= len(buf)
                yield buf

    headers = {
        "Content-Type": mime,
        "Accept-Ranges": "bytes",
        "Content-Length": str(length),
        "Content-Disposition": f'inline; filename="{file_path.name}"',
        "Cache-Control": "no-store",
    }
    if status == 206:
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    return Response(gen(), status=status, headers=headers, direct_passthrough=True)

@app.route("/stream/<int:entry_id>")
@login_required
def stream_video(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["file_path"]: abort(404)
    full = DOWNLOAD_DIR / row["file_path"]
    if not full.is_file(): abort(404)
    mime = _mime_for(full)

    mode = request.args.get("mode", "optimized")
    if mode == "basic":
        return send_file(str(full), mimetype=mime, conditional=True)
    return stream_optimized(full, mime)

@app.route("/download/<int:entry_id>")
@login_required
def download_video(entry_id):
    conn = get_db()
    row = conn.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone()
    conn.close()
    if not row or not row["file_path"]: abort(404)
    full = DOWNLOAD_DIR / row["file_path"]
    if not full.is_file(): abort(404)
    return send_file(str(full), as_attachment=True, download_name=full.name)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# Inject the download dir placeholder
python3 - "$APP_DIR/app.py" "$DOWNLOAD_DIR" <<'PYEOF'
import sys
p, d = sys.argv[1], sys.argv[2]
s = open(p).read().replace("__DOWNLOAD_DIR__", d)
open(p, "w").write(s)
PYEOF

# ------------------------------------------------------------
# [5/8] Templates
# ------------------------------------------------------------
cat > "$APP_DIR/templates/login.html" <<'HTML'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Login</title>
<style>
 body{font-family:system-ui,sans-serif;background:#111;color:#eee;display:flex;
      align-items:center;justify-content:center;height:100vh;margin:0}
 .card{background:#1c1c1c;padding:32px;border-radius:12px;width:320px}
 h1{margin:0 0 20px;font-size:20px}
 input{width:100%;padding:10px;margin-bottom:12px;background:#222;color:#eee;
       border:1px solid #333;border-radius:6px;box-sizing:border-box}
 button{width:100%;padding:10px;background:#2563eb;color:#fff;border:none;
        border-radius:6px;font-size:15px;cursor:pointer}
 .err{color:#f87171;margin-bottom:12px;font-size:13px}
</style></head><body>
<div class="card"><h1>Transmission Dashboard</h1>
{% if error %}<div class="err">{{ error }}</div>{% endif %}
<form method="post">
 <input name="username" placeholder="Username" autocomplete="username" required>
 <input name="password" type="password" placeholder="Password" autocomplete="current-password" required>
 <button type="submit">Login</button>
</form>
</div></body></html>
HTML

cat > "$APP_DIR/templates/dashboard.html" <<'HTML'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Transmission Dashboard</title>
<style>
 *{box-sizing:border-box}
 body{font-family:system-ui,sans-serif;margin:0;padding:16px;background:#111;color:#eee}
 h1{margin:0;font-size:20px}
 .topbar{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
 .meta{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));
       gap:10px;margin-bottom:16px}
 .meta-card{background:#1c1c1c;padding:10px 14px;border-radius:8px}
 .meta-card .label{font-size:11px;color:#aaa;text-transform:uppercase;letter-spacing:.5px}
 .meta-card .value{font-size:18px;font-weight:600;margin-top:2px}
 .meta-card .sub{font-size:11px;color:#888;margin-top:2px}
 .mini-bar{height:4px;background:#333;border-radius:2px;overflow:hidden;margin-top:6px}
 .mini-bar > div{height:100%;background:#4ade80}
 .add-form{display:flex;gap:8px;margin-bottom:14px}
 .add-form input{flex:1;padding:9px;background:#222;color:#eee;border:1px solid #333;border-radius:6px}
 button{background:#333;color:#eee;border:1px solid #444;padding:5px 9px;
        border-radius:5px;cursor:pointer;font-size:12px}
 button:hover{background:#444}
 button.primary{background:#2563eb;border-color:#2563eb}
 button.danger{background:#b91c1c;border-color:#b91c1c}
 button.warn{background:#ca8a04;border-color:#ca8a04}
 button.ok{background:#16a34a;border-color:#16a34a}
 table{width:100%;border-collapse:collapse;background:#181818;border-radius:8px;overflow:hidden}
 th,td{padding:8px 10px;text-align:left;border-bottom:1px solid #2a2a2a;font-size:13px;vertical-align:middle}
 th{background:#222;font-weight:500;position:sticky;top:0}
 .prog-wrap{display:flex;flex-direction:column;gap:4px;min-width:150px}
 .prog-row{display:flex;align-items:center;gap:6px}
 .prog-label{font-size:10px;color:#aaa;width:14px}
 .bar{flex:1;height:7px;background:#333;border-radius:4px;overflow:hidden}
 .bar > div{height:100%;transition:width .3s}
 .dl-fill{background:#4ade80}
 .ul-fill{background:#60a5fa}
 .prog-val{font-size:11px;color:#bbb;width:38px;text-align:right}
 .status{padding:2px 7px;border-radius:4px;font-size:11px;font-weight:500;white-space:nowrap}
 .st-downloading{background:#2563eb}
 .st-seeding{background:#16a34a}
 .st-stopped,.st-paused{background:#444}
 .st-completed{background:#16a34a}
 .st-uploading{background:#0891b2}
 .st-uploaded{background:#059669}
 .st-upload-failed{background:#b91c1c}
 .st-deleted,.st-torrent-removed,.st-cancelled{background:#7f1d1d}
 .st-unknown,.st-checking,.st-download-wait,.st-seed-wait,.st-check-wait{background:#ca8a04}
 .st-not-added,.st-not-found{background:#374151}
 .actions{display:flex;flex-wrap:wrap;gap:4px}
 .modal-backdrop{display:none;position:fixed;inset:0;background:rgba(0,0,0,.85);
                 align-items:center;justify-content:center;z-index:100}
 .modal-backdrop.open{display:flex}
 .modal{background:#1c1c1c;border-radius:10px;padding:16px;width:min(900px,95vw);
        max-height:90vh;display:flex;flex-direction:column;gap:10px}
 .modal video{width:100%;max-height:70vh;background:#000;border-radius:6px}
 .modal .close{align-self:flex-end}
 .pagination{display:flex;gap:8px;align-items:center;margin-top:12px}
 .pagination button{padding:6px 12px}
 .tag{font-size:10px;background:#333;padding:2px 6px;border-radius:3px;color:#aaa;margin-left:4px}
</style></head><body>

<div class="topbar">
  <h1>Transmission Dashboard</h1>
  <div>
    <span style="margin-right:10px">{{ current_user }} <span class="tag">{{ current_role }}</span></span>
    <a href="/logout" style="color:#93c5fd">Logout</a>
  </div>
</div>

<div class="meta" id="meta"></div>

{% if is_admin %}
<form class="add-form" onsubmit="addTorrent(event)">
  <input id="addUrl" placeholder="Magnet link or .torrent URL" />
  <button type="submit" class="primary">Add Torrent</button>
</form>
{% endif %}

<table>
<thead><tr>
  <th style="width:32%">Name</th>
  <th style="width:12%">Status</th>
  <th style="width:18%">Progress</th>
  <th style="width:8%">Size</th>
  <th style="width:10%">Speed</th>
  <th style="width:20%">Actions</th>
</tr></thead>
<tbody id="list"></tbody>
</table>

<div class="pagination" id="pagination"></div>

<div class="modal-backdrop" id="videoModal">
  <div class="modal">
    <button class="close" onclick="closeVideo()">✕ Close</button>
    <div id="videoTitle" style="font-weight:600"></div>
    <video id="videoPlayer" controls preload="metadata"></video>
    <div style="display:flex;gap:12px;align-items:center">
      <a id="downloadLink" href="#" style="color:#93c5fd">Download file</a>
      <a id="basicLink" href="#" style="color:#93c5fd;font-size:12px">Try basic stream</a>
    </div>
  </div>
</div>

<script>
const IS_ADMIN = {{ 'true' if is_admin else 'false' }};
const STATUS_LABEL = {
  "stopped":"Paused","downloading":"Downloading","seeding":"Seeding",
  "checking":"Checking","check wait":"Queued","download wait":"Queued",
  "seed wait":"Queued","completed":"Completed","uploading":"Uploading",
  "uploaded":"Uploaded","upload_failed":"Upload failed","cancelled":"Cancelled",
  "file_deleted":"File deleted","torrent_removed":"Torrent removed",
  "not_added":"Not added","not_found":"Not found","unknown":"Unknown",
};

function fmtBytes(n){ if(!n) return "0 B"; const u=["B","KB","MB","GB","TB"]; let i=0;
  while(n>=1024 && i<u.length-1){ n/=1024; i++; } return n.toFixed(2)+" "+u[i]; }
function fmtSpeed(n){ return fmtBytes(n||0)+"/s"; }
function escapeHtml(s){ return String(s).replace(/[&<>"']/g,c=>({
  "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c])); }

function computeStatus(t){
  if(t.upload_status === "completed") return "uploaded";
  if(t.upload_status === "uploading")  return "uploading";
  if(t.upload_status === "failed")     return "upload_failed";
  if(t.file_deleted && t.torrent_removed) return "cancelled";
  if(t.file_deleted) return "file_deleted";
  if(t.torrent_removed) return "torrent_removed";
  if(t.download_progress >= 100 && t.has_local_file) return "completed";
  if(t.download_progress >= 100) return "completed";
  return (t.download_status || "unknown").replace(/\s+/g,"-");
}

async function refreshMeta(){
  try{
    const m = await fetch("/api/metadata").then(r=>r.json());
    const d = m.disk || {}, r = m.ram || {}, c = m.cpu || {};
    document.getElementById("meta").innerHTML = `
      <div class="meta-card">
        <div class="label">Disk</div>
        <div class="value">${d.used_gb||0} / ${d.total_gb||0} GB</div>
        <div class="sub">${d.percent||0}% used</div>
        <div class="mini-bar"><div style="width:${d.percent||0}%"></div></div>
      </div>
      <div class="meta-card">
        <div class="label">Downloads dir</div>
        <div class="value">${m.downloads_gb||0} GB</div>
        <div class="sub">${m.active_torrents||0} active</div>
      </div>
      <div class="meta-card">
        <div class="label">Download</div>
        <div class="value" style="color:#4ade80">${fmtSpeed(m.download_speed)}</div>
        <div class="sub">total</div>
      </div>
      <div class="meta-card">
        <div class="label">Upload</div>
        <div class="value" style="color:#60a5fa">${fmtSpeed(m.upload_speed)}</div>
        <div class="sub">total</div>
      </div>
      <div class="meta-card">
        <div class="label">RAM</div>
        <div class="value">${r.used_gb||0} / ${r.total_gb||0} GB</div>
        <div class="sub">${r.percent||0}% used</div>
        <div class="mini-bar"><div style="width:${r.percent||0}%;background:#a78bfa"></div></div>
      </div>
      <div class="meta-card">
        <div class="label">CPU</div>
        <div class="value">${c.percent!=null?c.percent+"%":"-"}</div>
        <div class="sub">load ${c.load_1m!=null?c.load_1m:"-"}</div>
      </div>
    `;
  }catch(e){ console.error(e); }
}

let currentPage = 1, totalPages = 1;

async function refreshItems(page){
  if(page) currentPage = page;
  try{
    const r = await fetch(`/api/items?page=${currentPage}`).then(r=>r.json());
    totalPages = r.total_pages || 1;
    const rows = r.items.map(t=>{
      const dlPct = t.download_progress || 0;
      const ulPct = t.upload_progress || 0;
      const status = computeStatus(t);
      const name = t.name || "Unnamed";
      const size = t.total_size || t.size_bytes || 0;
      const speed = `${fmtSpeed(t.download_rate)} / ${fmtSpeed(t.upload_rate)}`;

      // Build action buttons based on role
      let actions = "";
      if(t.has_local_file){
        actions += `<button class="primary" onclick="playVideo(${t.id},'${escapeHtml(name).replace(/'/g,"\\'")}')">▶ Play</button>`;
        actions += `<a href="/download/${t.id}" style="display:inline-block;background:#333;color:#eee;border:1px solid #444;padding:5px 9px;border-radius:5px;font-size:12px;text-decoration:none">⬇</a>`;
      }
      if(t.gofile_url){
        actions += `<a href="${escapeHtml(t.gofile_url)}" target="_blank" style="display:inline-block;background:#059669;color:#fff;padding:5px 9px;border-radius:5px;font-size:12px;text-decoration:none">GoFile</a>`;
      }

      if(IS_ADMIN){
        if(t.can_pause) actions += `<button onclick="act('pause',${t.id})">⏸</button>`;
        if(t.can_resume) actions += `<button onclick="act('resume',${t.id})">▶</button>`;
        actions += `<button onclick="act('resubmit',${t.id})" title="Create new entry, reusing file if present">↻ Resubmit</button>`;
        actions += `<button class="warn" onclick="del('delete-torrent',${t.id})" title="Remove from Transmission, keep file">🗑 Torrent</button>`;
        actions += `<button class="warn" onclick="del('delete-file',${t.id})" title="Delete file only">🗑 File</button>`;
        actions += `<button class="danger" onclick="del('delete-entry',${t.id})" title="Delete DB entry completely">🗑 Entry</button>`;
      } else {
        // User: only cancel (remove torrent + part file)
        if(!t.file_deleted || !t.torrent_removed){
          actions += `<button class="danger" onclick="cancelEntry(${t.id})" title="Remove torrent and part file">✕ Cancel</button>`;
        }
      }

      return `<tr>
        <td>
          <div style="font-weight:500">${escapeHtml(name)}</div>
          ${t.unique_key?`<div class="tag">${escapeHtml(t.unique_key)}</div>`:""}
          ${t.upload_error?`<div style="color:#f87171;font-size:11px;margin-top:2px">${escapeHtml(t.upload_error)}</div>`:""}
        </td>
        <td><span class="status st-${status}">${STATUS_LABEL[status]||status}</span></td>
        <td>
          <div class="prog-wrap">
            <div class="prog-row">
              <span class="prog-label">↓</span>
              <div class="bar"><div class="dl-fill" style="width:${dlPct}%"></div></div>
              <span class="prog-val">${dlPct.toFixed(0)}%</span>
            </div>
            <div class="prog-row">
              <span class="prog-label">↑</span>
              <div class="bar"><div class="ul-fill" style="width:${ulPct}%"></div></div>
              <span class="prog-val">${ulPct.toFixed(0)}%</span>
            </div>
          </div>
        </td>
        <td>${fmtBytes(size)}</td>
        <td>${speed}</td>
        <td><div class="actions">${actions}</div></td>
      </tr>`;
    }).join("");
    document.getElementById("list").innerHTML =
      rows || '<tr><td colspan="6" style="text-align:center;padding:24px;color:#666">No torrents</td></tr>';
    renderPagination();
  }catch(e){ console.error(e); }
}

function renderPagination(){
  const el = document.getElementById("pagination");
  if(totalPages <= 1){ el.innerHTML = ""; return; }
  el.innerHTML = `
    <button ${currentPage<=1?"disabled":""} onclick="refreshItems(${currentPage-1})">← Prev</button>
    <span>Page ${currentPage} / ${totalPages}</span>
    <button ${currentPage>=totalPages?"disabled":""} onclick="refreshItems(${currentPage+1})">Next →</button>`;
}

async function act(action, id){
  const r = await fetch(`/api/items/${id}/${action}`, {method:"POST"}).then(r=>r.json());
  if(r.error) alert(r.error);
  if(action === "resubmit" && r.success){
    const msg = r.reused_file ? "New entry created (reusing existing file — will re-upload)"
                              : "New entry created (will re-download and upload)";
    console.log(msg);
  }
  refreshItems(); refreshMeta();
}

async function del(action, id){
  const labels = {
    "delete-torrent": "Remove torrent from Transmission? File will be kept.",
    "delete-file":    "Delete the file from disk? Torrent will be paused.",
    "delete-entry":   "Delete the DB entry? Also removes torrent and file.",
  };
  if(!confirm(labels[action] || "Delete?")) return;
  const r = await fetch(`/api/items/${id}/${action}`, {method:"DELETE"}).then(r=>r.json());
  if(r.error) alert(r.error);
  refreshItems(); refreshMeta();
}

async function cancelEntry(id){
  if(!confirm("Cancel this torrent and delete its part file?")) return;
  const r = await fetch(`/api/items/${id}/cancel`, {method:"POST"}).then(r=>r.json());
  if(r.error) alert(r.error);
  refreshItems(); refreshMeta();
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
  else { document.getElementById("addUrl").value=""; refreshItems(1); }
}

function playVideo(entryId, name){
  const video = document.getElementById("videoPlayer");
  video.src = `/stream/${entryId}`;
  document.getElementById("downloadLink").href = `/download/${entryId}`;
  document.getElementById("basicLink").href = `/stream/${entryId}?mode=basic`;
  document.getElementById("videoTitle").textContent = name || "";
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

refreshMeta();
refreshItems(1);
setInterval(refreshMeta, 5000);
setInterval(()=>refreshItems(), 3000);
</script>
</body></html>
HTML

chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# ------------------------------------------------------------
# [6/8] venv + Flask systemd
# ------------------------------------------------------------
echo "=== [6/8] Creating Flask service ==="
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --upgrade pip >/dev/null
"$VENV_DIR/bin/pip" install flask requests requests-toolbelt psutil >/dev/null
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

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
sleep 2
if ! systemctl is-active --quiet transmission-dashboard; then
    echo "ERROR: transmission-dashboard failed to start." >&2
    systemctl status transmission-dashboard --no-pager >&2 || true
    exit 1
fi
echo "Dashboard running on http://127.0.0.1:5000"

# ------------------------------------------------------------
# [7/8] cloudflared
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
# [8/8] Cloudflare quick tunnel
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
systemctl start cloudflared-quick

PUBLIC_URL=""
for i in $(seq 1 20); do
    PUBLIC_URL="$(grep -Eo 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' \
                   /tmp/cloudflared.log 2>/dev/null | tail -n1 || true)"
    [[ -n "$PUBLIC_URL" ]] && break
    sleep 1
done

if command -v ufw >/dev/null 2>&1; then
    ufw allow 9091/tcp >/dev/null 2>&1 || true
    ufw allow 5000/tcp >/dev/null 2>&1 || true
fi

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
    echo " Public URL:     (not captured — check /tmp/cloudflared.log)"
fi
echo
echo " Logins:         admin / admin123   |   user / user123"
echo "============================================================"
