#!/bin/bash
# ============================================================
# Transmission Dashboard — Ubuntu (optimized)
# Features:
#   - Auto-remove torrent from Transmission once 100% downloaded
#   - 50 GB downloads-dir cap (oldest first, DB entries preserved)
#   - 50 GB per-torrent cap, 50 concurrent downloads
#   - RBAC: admin = full control, user = view/play/resubmit/cancel
#   - GoFile upload with live progress
#   - Optimized Range-based video streaming + basic fallback
#   - Live metadata bar (disk, RAM, CPU, speeds)
#   - Daily-rotated logs, 7-day retention, admin log viewer
#
# Usage:
#   sudo bash setup-all.sh
#   sudo TARGET_USER=ubuntu bash setup-all.sh
# ============================================================
set -euo pipefail

. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) ;;
    *) echo "Ubuntu/Debian only (got ${PRETTY_NAME:-unknown})." >&2; exit 1 ;;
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
LOG_DIR="/var/log/transmission-dashboard"
APP_USER="transmission-dash"
CONFIG_FILE="/etc/transmission-daemon/settings.json"
RESUME_DIR="/var/lib/transmission-daemon/.config/transmission-daemon/resume"

MAX_DOWNLOAD_SIZE_GB=50
MAX_TORRENT_SIZE_GB=50
MAX_QUEUE_SIZE=50

echo "OS:             ${PRETTY_NAME:-unknown}"
echo "Target user:    $TARGET_USER (home=$USER_HOME)"
echo "Download dir:   $DOWNLOAD_DIR"
echo "Limits:         dir=${MAX_DOWNLOAD_SIZE_GB}GB  per-torrent=${MAX_TORRENT_SIZE_GB}GB  queue=${MAX_QUEUE_SIZE}"

# ------------------------------------------------------------
# [0/8] Cleanup
# ------------------------------------------------------------
echo "=== [0/8] Cleaning filesystem ==="
systemctl stop transmission-dashboard 2>/dev/null || true
systemctl stop transmission-daemon   2>/dev/null || true
systemctl stop cloudflared-quick     2>/dev/null || true
rm -rf "$APP_DIR" 2>/dev/null || true
rm -f  /tmp/cloudflared.log 2>/dev/null || true
for legacy in /var/lib/transmission-daemon/downloads /var/lib/transmission-daemon/incomplete; do
    [[ -d "$legacy" ]] && rm -rf "$legacy" 2>/dev/null || true
done
mkdir -p "$DOWNLOAD_DIR"
if [[ -d "$DOWNLOADS_PARENT" ]]; then
    find "$DOWNLOADS_PARENT" -mindepth 1 -maxdepth 1 \
        ! -name "torrent_downloads" -exec rm -rf {} + 2>/dev/null || true
fi
mkdir -p "$LOG_DIR"
chown -R "$APP_USER:$APP_USER" "$LOG_DIR" 2>/dev/null || true

# ------------------------------------------------------------
# [1/8] Install dependencies
# ------------------------------------------------------------
echo "=== [1/8] Installing dependencies ==="
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y transmission-daemon python3 python3-pip python3-venv sqlite3 curl jq

TX_USER="debian-transmission"
TX_GROUP="debian-transmission"
id -u "$TX_USER" >/dev/null 2>&1 || { echo "ERROR: $TX_USER missing." >&2; exit 1; }

# ------------------------------------------------------------
# [2/8] Configure Transmission
# ------------------------------------------------------------
echo "=== [2/8] Configuring Transmission ==="

# Pipefail-safe service detection
TX_SERVICE=""
for svc in transmission-daemon transmission; do
    if systemctl cat "${svc}.service" >/dev/null 2>&1; then TX_SERVICE="$svc"; break; fi
done
[[ -z "$TX_SERVICE" ]] && { echo "ERROR: no Transmission unit." >&2; exit 1; }
echo "Using service: $TX_SERVICE"

systemctl stop "$TX_SERVICE" 2>/dev/null || true
if [[ ! -f "$CONFIG_FILE" ]]; then
    systemctl start "$TX_SERVICE"; sleep 2; systemctl stop "$TX_SERVICE"
fi
[[ ! -f "$CONFIG_FILE" ]] && { echo "ERROR: no settings.json." >&2; exit 1; }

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
try:
    d = json.load(open(sys.argv[1])); d["download-dir"] = sys.argv[2]
    json.dump(d, open(sys.argv[1], "w"))
except Exception: pass
PYEOF
    done
    chown -R "$TX_USER:$TX_GROUP" "$RESUME_DIR"
fi

python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" "$MAX_QUEUE_SIZE" <<'EOF'
import json, sys
path, dl, qsz = sys.argv[1], sys.argv[2], int(sys.argv[3])
cfg = json.load(open(path))
cfg.update({
    "rpc-enabled": True,
    "rpc-port": 9091,
    "rpc-authentication-required": False,
    "rpc-username": "", "rpc-password": "",
    "rpc-whitelist-enabled": False, "rpc-whitelist": "0.0.0.0",
    "rpc-host-whitelist-enabled": False, "rpc-host-whitelist": "*",
    "download-dir": dl,
    "incomplete-dir-enabled": False,
    "umask": 0,
    "download-queue-enabled": True,
    "download-queue-size": qsz,
    "seed-queue-enabled": True,
    "seed-queue-size": qsz,
    "seedRatioLimit": 0,
    "seedRatioLimited": True,
})
json.dump(cfg, open(path, "w"), indent=2)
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
systemctl is-active --quiet "$TX_SERVICE" || { systemctl status "$TX_SERVICE" --no-pager >&2; exit 1; }
echo "Transmission RPC HTTP $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9091/transmission/rpc || true)"

# ------------------------------------------------------------
# [3/8] Flask skeleton
# ------------------------------------------------------------
echo "=== [3/8] Creating Flask dashboard ==="
useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" 2>/dev/null || true
mkdir -p "$APP_DIR/templates" "$LOG_DIR"
chown -R "$APP_USER:$APP_USER" "$LOG_DIR"

# ------------------------------------------------------------
# [4/8] app.py
# ------------------------------------------------------------
cat > "$APP_DIR/app.py" <<'PYEOF'
import os, json, uuid, sqlite3, time, threading, subprocess, mimetypes
import urllib.request, urllib.error, urllib.parse
from pathlib import Path
from datetime import datetime
from functools import wraps
import logging
from logging.handlers import TimedRotatingFileHandler

import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import (
    Flask, render_template, request, jsonify,
    redirect, url_for, session, send_file, abort, Response,
)

# ---------------- Config ----------------
app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", "__DOWNLOAD_DIR__"))
DB_PATH      = Path(__file__).parent / "dashboard.db"
LOG_DIR      = Path(os.environ.get("LOG_DIR", "/var/log/transmission-dashboard"))
LOG_DIR.mkdir(parents=True, exist_ok=True)

MAX_DOWNLOAD_SIZE_GB = int(os.environ.get("MAX_DIR_GB", "50"))
MAX_TORRENT_SIZE_GB  = int(os.environ.get("MAX_TORRENT_GB", "50"))
MAX_QUEUE_SIZE       = int(os.environ.get("MAX_QUEUE", "50"))
TRANSMISSION_RPC     = os.environ.get("TRANSMISSION_RPC",
                                      "http://127.0.0.1:9091/transmission/rpc")
GOFILE_API  = "https://upload.gofile.io/uploadFile"
VIDEO_EXTS  = (".mp4", ".mkv")

USERS = {
    "admin": {"password": os.environ.get("ADMIN_PASS", "admin123"), "role": "admin"},
    "user":  {"password": os.environ.get("USER_PASS",  "user123"),  "role": "user"},
}

# ---------------- Logging (7-day retention) ----------------
handler = TimedRotatingFileHandler(
    str(LOG_DIR / "app.log"),
    when="midnight", backupCount=7, encoding="utf-8",
)
handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(message)s"))
logger = logging.getLogger("dashboard")
logger.setLevel(logging.INFO)
logger.addHandler(handler)
sh = logging.StreamHandler()
sh.setFormatter(handler.formatter)
logger.addHandler(sh)

def log(msg, level="info"):
    getattr(logger, level)(msg)

# ---------------- Transmission RPC ----------------
_tx_sid = None
_tx_lock = threading.Lock()

def _rpc(method, arguments=None, _retry=True):
    global _tx_sid
    payload = {"method": method, "arguments": arguments or {}}
    req = urllib.request.Request(TRANSMISSION_RPC,
                                 data=json.dumps(payload).encode(), method="POST")
    req.add_header("Content-Type", "application/json")
    with _tx_lock:
        sid = _tx_sid
    if sid:
        req.add_header("X-Transmission-Session-Id", sid)
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        if e.code == 409 and _retry:
            with _tx_lock:
                _tx_sid = e.headers.get("X-Transmission-Session-Id")
            return _rpc(method, arguments, _retry=False)
        raise

def live_torrents():
    try:
        r = _rpc("torrent-get", {
            "fields": ["id","name","percentDone","rateDownload","rateUpload",
                       "totalSize","status","downloadDir","eta","files"]
        })
        return {t["id"]: t for t in r.get("arguments", {}).get("torrents", [])}
    except Exception as e:
        log(f"live_torrents failed: {e}", "error")
        return {}

def tx_add(magnet):
    try:
        r = _rpc("torrent-add", {"filename": magnet})
        a = r.get("arguments", {})
        return a.get("torrent-added") or a.get("torrent-duplicate")
    except Exception as e:
        log(f"tx_add failed: {e}", "error")
        return None

def tx_remove(tid, delete_local=False):
    try: _rpc("torrent-remove", {"ids": [tid], "delete-local-data": delete_local}); return True
    except Exception: return False

def tx_stop(tid):
    try: _rpc("torrent-stop", {"ids": [tid]}); return True
    except Exception: return False

def tx_start(tid):
    try: _rpc("torrent-start", {"ids": [tid]}); return True
    except Exception: return False

def magnet_name(m):
    try:
        if "?" in m:
            p = urllib.parse.parse_qs(m.split("?", 1)[1])
            if p.get("dn"): return p["dn"][0]
    except Exception: pass
    return None

# ---------------- Database ----------------
def db():
    c = sqlite3.connect(DB_PATH)
    c.row_factory = sqlite3.Row
    return c

def init_db():
    c = db()
    c.execute("""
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
    c.commit(); c.close()
init_db()

def upd(entry_id, **fields):
    if not fields: return
    cols = ", ".join(f"{k}=?" for k in fields)
    vals = list(fields.values()) + [entry_id]
    c = db(); c.execute(f"UPDATE torrents SET {cols} WHERE id=?", vals); c.commit(); c.close()

# ---------------- Auth / RBAC ----------------
def login_required(f):
    @wraps(f)
    def d(*a, **k):
        if not session.get("logged_in"): return redirect(url_for("login"))
        return f(*a, **k)
    return d

def admin_required(f):
    @wraps(f)
    def d(*a, **k):
        if not session.get("logged_in"): return redirect(url_for("login"))
        if session.get("role") != "admin": return jsonify({"error": "Admin only"}), 403
        return f(*a, **k)
    return d

@app.context_processor
def inject_ctx():
    return {
        "current_user": session.get("username"),
        "current_role": session.get("role"),
        "is_admin": session.get("role") == "admin",
    }

@app.route("/login", methods=["GET","POST"])
def login():
    if request.method == "POST":
        u = request.form.get("username","").strip()
        p = request.form.get("password","")
        user = USERS.get(u)
        if user and user["password"] == p:
            session["logged_in"] = True
            session["username"] = u
            session["role"] = user["role"]
            log(f"Login: {u} ({user['role']})")
            return redirect(url_for("dashboard"))
        log(f"Failed login: {u}", "warning")
        return render_template("login.html", error="Invalid credentials")
    return render_template("login.html", error=None)

@app.route("/logout")
def logout():
    log(f"Logout: {session.get('username')}")
    session.clear()
    return redirect(url_for("login"))

# ---------------- Helpers ----------------
def dir_size_bytes():
    try:
        out = subprocess.check_output(["du","-sb",str(DOWNLOAD_DIR)], timeout=20)
        return int(out.split()[0])
    except Exception: return 0

def safe_unlink(p: Path):
    try:
        if p.is_file(): p.unlink(); return True
    except OSError: pass
    return False

def find_video_in_torrent(t):
    ddir = Path(t.get("downloadDir", str(DOWNLOAD_DIR)))
    for f in t.get("files", []):
        n = f.get("name","")
        if not n.lower().endswith(VIDEO_EXTS): continue
        full = ddir / n
        if full.is_file() and full.stat().st_size > 0:
            return full
    return None

def find_file_by_name(name):
    if not name or not DOWNLOAD_DIR.is_dir(): return None
    lname = name.lower()
    base = lname.rsplit(".",1)[0] if "." in lname else lname
    for p in DOWNLOAD_DIR.rglob("*"):
        if not p.is_file(): continue
        pn = p.name.lower()
        if pn == lname or pn.rsplit(".",1)[0] == base:
            return p
    return None

# ---------------- GoFile upload ----------------
def upload_gofile(path: Path, on_progress=None):
    last = -1
    with open(path, "rb") as fh:
        enc = MultipartEncoder(fields={"file": (path.name, fh, "application/octet-stream")})
        def cb(mon):
            nonlocal last
            if mon.len:
                pct = min(99, int(mon.bytes_read / mon.len * 100))
                if pct != last:
                    last = pct
                    if on_progress: on_progress(pct)
        monitor = MultipartEncoderMonitor(enc, cb)
        r = requests.post(GOFILE_API, data=monitor,
                          headers={"Content-Type": monitor.content_type},
                          timeout=(30, 3600))
        r.raise_for_status()
        data = r.json()
        if data.get("status") != "ok":
            raise RuntimeError(data.get("message", "Upload failed"))
        fd = data.get("data", {})
        link = fd.get("downloadPage") or fd.get("link")
        if not link: raise RuntimeError("No URL returned")
        return {"link": link, "name": fd.get("fileName") or path.name}

# ---------------- Worker: auto-remove completed / oversized ----------------
def auto_remove_worker():
    """Remove torrents from Transmission when 100% done (keep file)."""
    while True:
        try:
            c = db()
            rows = c.execute("""
                SELECT id, name, transmission_id FROM torrents
                WHERE transmission_id IS NOT NULL AND torrent_removed = 0
            """).fetchall()
            c.close()
            if rows:
                live = live_torrents()
                for r in rows:
                    t = live.get(r["transmission_id"])
                    if not t: continue
                    size = t.get("totalSize", 0) or 0
                    pct  = t.get("percentDone", 0) or 0
                    st   = t.get("status", 0)

                    # Oversized torrent — reject
                    if size > MAX_TORRENT_SIZE_GB * 1024**3:
                        log(f"Rejecting oversized torrent {r['name']} "
                            f"({size/1024**3:.1f} GB > {MAX_TORRENT_SIZE_GB} GB)", "warning")
                        tx_remove(r["transmission_id"], delete_local=True)
                        upd(r["id"], transmission_id=None, torrent_removed=1,
                            file_deleted=1, upload_status="failed",
                            upload_error=f"Torrent too large ({size/1024**3:.1f} GB)")
                        continue

                    # Completed — remove from Transmission
                    if pct >= 1.0 and st in (0, 5, 6):
                        v = find_video_in_torrent(t)
                        if v:
                            try: rel = str(v.relative_to(DOWNLOAD_DIR))
                            except ValueError: rel = str(v)
                            upd(r["id"], file_path=rel,
                                size_bytes=v.stat().st_size,
                                torrent_removed=1, transmission_id=None,
                                upload_status="not_started")
                        else:
                            upd(r["id"], torrent_removed=1, transmission_id=None)
                        tx_remove(r["transmission_id"], delete_local=False)
                        log(f"Auto-removed completed torrent: {r['name']}")
        except Exception as e:
            log(f"auto_remove_worker: {e}", "error")
        time.sleep(5)

threading.Thread(target=auto_remove_worker, daemon=True).start()

# ---------------- Worker: GoFile upload ----------------
_upload_lock = threading.Lock()

def upload_worker():
    while True:
        try:
            if not _upload_lock.acquire(blocking=False):
                time.sleep(5); continue
            try:
                c = db()
                row = c.execute("""
                    SELECT * FROM torrents
                    WHERE upload_status IN ('not_started','failed')
                      AND file_deleted = 0
                      AND file_path IS NOT NULL
                    ORDER BY id ASC LIMIT 1
                """).fetchone()
                c.close()
                if not row: continue

                fp = DOWNLOAD_DIR / row["file_path"]
                if not fp.is_file():
                    upd(row["id"], upload_status="failed",
                        upload_error="File missing on disk")
                    continue

                upd(row["id"], upload_status="uploading", upload_progress=0,
                    upload_error=None, size_bytes=fp.stat().st_size)
                log(f"Upload start: {row['name']}")
                def cb(p): upd(row["id"], upload_progress=p)
                try:
                    res = upload_gofile(fp, on_progress=cb)
                    upd(row["id"], upload_status="completed",
                        upload_progress=100, gofile_url=res["link"])
                    log(f"Upload complete: {row['name']} → {res['link']}")
                except Exception as e:
                    upd(row["id"], upload_status="failed",
                        upload_error=str(e)[:500], upload_progress=0)
                    log(f"Upload failed: {row['name']} — {e}", "error")
            finally:
                _upload_lock.release()
        except Exception as e:
            log(f"upload_worker: {e}", "error")
        time.sleep(15)

threading.Thread(target=upload_worker, daemon=True).start()

# ---------------- Worker: 50 GB cap cleanup ----------------
def cap_worker():
    cap = MAX_DOWNLOAD_SIZE_GB * 1024**3
    while True:
        try:
            if DOWNLOAD_DIR.is_dir():
                c = db()
                protected = {r["file_path"] for r in c.execute(
                    "SELECT file_path FROM torrents WHERE upload_status='uploading' "
                    "AND file_path IS NOT NULL"
                ).fetchall()}
                c.close()

                files = []
                for root, _, fnames in os.walk(DOWNLOAD_DIR):
                    for fn in fnames:
                        full = Path(root) / fn
                        try:
                            stt = full.stat()
                            rel = str(full.relative_to(DOWNLOAD_DIR))
                            if rel in protected: continue
                            files.append((stt.st_mtime, stt.st_size, full, rel))
                        except (OSError, ValueError): pass

                total = sum(x[1] for x in files)
                if total > cap:
                    files.sort(key=lambda x: x[0])
                    for mtime, size, full, rel in files:
                        if total <= cap: break
                        if safe_unlink(full):
                            total -= size
                            # Update ALL entries referencing this file
                            c = db()
                            c.execute("""UPDATE torrents
                                         SET file_deleted=1, file_path=NULL, size_bytes=0
                                         WHERE file_path=?""", (rel,))
                            c.commit(); c.close()
                            log(f"Cap cleanup: deleted {rel} ({size/1024**2:.1f} MB)")
        except Exception as e:
            log(f"cap_worker: {e}", "error")
        time.sleep(60)

threading.Thread(target=cap_worker, daemon=True).start()

# ---------------- Metadata ----------------
def get_metadata():
    import shutil
    d = shutil.disk_usage("/")
    meta = {
        "disk": {
            "total_gb": round(d.total/1024**3, 2),
            "used_gb":  round(d.used /1024**3, 2),
            "percent":  round(d.used / d.total * 100, 1),
        },
        "downloads_gb":  round(dir_size_bytes()/1024**3, 2),
        "download_speed": 0, "upload_speed": 0, "active": 0,
        "ram": {}, "cpu": {},
    }
    try:
        for t in live_torrents().values():
            meta["download_speed"] += int(t.get("rateDownload",0) or 0)
            meta["upload_speed"]   += int(t.get("rateUpload",  0) or 0)
            if t.get("status") in (3,4,6): meta["active"] += 1
    except Exception: pass
    try:
        import psutil
        m = psutil.virtual_memory()
        meta["ram"] = {"used_gb": round(m.used/1024**3,2),
                       "total_gb": round(m.total/1024**3,2),
                       "percent": m.percent}
        meta["cpu"] = {"percent": psutil.cpu_percent(interval=0.05),
                       "load":    round(os.getloadavg()[0], 2)}
    except Exception:
        try:
            mem = {}
            for line in open("/proc/meminfo"):
                p = line.split()
                if len(p) >= 2: mem[p[0].rstrip(":")] = int(p[1])
            tot = mem.get("MemTotal",0); av = mem.get("MemAvailable", mem.get("MemFree",0))
            used = tot - av
            meta["ram"] = {"used_gb": round(used/1024**2,2),
                           "total_gb": round(tot/1024**2,2),
                           "percent": round(used/tot*100,1) if tot else 0}
        except Exception: pass
    return meta

# ---------------- Routes ----------------
@app.route("/health")
def health():
    return jsonify({"status":"healthy","ts":datetime.now().isoformat()})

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
    pp = 50
    live = live_torrents()
    c = db()
    rows = c.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall()
    c.close()

    items = []
    for row in rows:
        it = dict(row)
        tid = it.get("transmission_id")
        lt = live.get(tid) if tid else None
        it.update({
            "download_progress":0.0, "download_status":"not_added",
            "download_rate":0, "upload_rate":0,
            "total_size": it.get("size_bytes",0) or 0,
            "eta":-1, "can_pause":False, "can_resume":False,
            "has_local_file":False,
        })
        if it.get("file_deleted") and it.get("torrent_removed"):
            it["download_status"] = "cancelled"
        elif it.get("file_deleted"):
            it["download_status"] = "file_deleted"
        elif it.get("torrent_removed"):
            it["download_status"] = "completed"
        elif not tid:
            it["download_status"] = "not_added"
        elif lt:
            pct = float(lt.get("percentDone",0) or 0)
            it["download_progress"] = round(pct*100, 1)
            sc = lt.get("status",0)
            it["download_status"] = {
                0:"paused",1:"queued",2:"checking",3:"queued",
                4:"downloading",5:"queued",6:"seeding",
            }.get(sc,"unknown")
            it["download_rate"] = int(lt.get("rateDownload",0) or 0)
            it["upload_rate"]   = int(lt.get("rateUpload",0) or 0)
            it["total_size"]    = int(lt.get("totalSize",0) or 0)
            it["eta"] = int(lt.get("eta",-1) or -1)
            it["can_pause"]  = sc in (3,4)
            it["can_resume"] = sc == 0
        else:
            it["download_status"] = "not_found"

        fp = it.get("file_path")
        if fp and not it.get("file_deleted"):
            it["has_local_file"] = (DOWNLOAD_DIR / fp).is_file()
        items.append(it)

    total = len(items)
    total_pages = max(1, (total + pp - 1) // pp)
    page = min(page, total_pages)
    start = (page - 1) * pp
    return jsonify({
        "items": items[start:start+pp], "page":page,
        "per_page":pp, "total":total, "total_pages":total_pages,
    })

# Admin: add
@app.route("/api/items/add", methods=["POST"])
@admin_required
def api_add():
    data = request.get_json() or {}
    magnet = (data.get("magnet") or "").strip()
    if not magnet: return jsonify({"error": "Magnet required"}), 400

    # Queue size guard
    c = db()
    active = c.execute(
        "SELECT COUNT(*) FROM torrents WHERE torrent_removed=0 AND file_deleted=0"
    ).fetchone()[0]
    c.close()
    if active >= MAX_QUEUE_SIZE:
        return jsonify({"error": f"Queue full ({MAX_QUEUE_SIZE} active max)"}), 400

    key = uuid.uuid4().hex[:16].upper()
    name = magnet_name(magnet) or "Unnamed"
    t = tx_add(magnet)
    tid = t.get("id") if t else None
    if t and t.get("name"): name = t["name"]
    elif tid:
        lt = live_torrents().get(tid)
        if lt and lt.get("name"): name = lt["name"]

    c = db()
    try:
        c.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) "
            "VALUES (?,?,?,?,?,?)",
            (key, magnet, name, datetime.now().isoformat(),
             tid, session.get("username","admin")))
        c.commit()
    except sqlite3.IntegrityError:
        c.close(); return jsonify({"error":"Duplicate"}), 400
    c.close()
    log(f"Added: {name} (magnet key {key})")
    return jsonify({"success":True, "unique_key":key, "name":name})

# Admin: pause / resume
@app.route("/api/items/<int:eid>/pause", methods=["POST"])
@admin_required
def api_pause(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone(); c.close()
    if not r or not r["transmission_id"]: return jsonify({"error":"Not found"}), 404
    return jsonify({"success": tx_stop(r["transmission_id"])})

@app.route("/api/items/<int:eid>/resume", methods=["POST"])
@admin_required
def api_resume(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone(); c.close()
    if not r or not r["transmission_id"]: return jsonify({"error":"Not found"}), 404
    return jsonify({"success": tx_start(r["transmission_id"])})

# User + Admin: cancel (remove torrent + part file)
@app.route("/api/items/<int:eid>/cancel", methods=["POST"])
@login_required
def api_cancel(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone()
    if not r: c.close(); return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]:
        tx_remove(r["transmission_id"], delete_local=True)
    if r["file_path"]:
        safe_unlink(DOWNLOAD_DIR / r["file_path"])
    c.execute("""UPDATE torrents
                 SET torrent_removed=1, file_deleted=1, transmission_id=NULL,
                     file_path=NULL, size_bytes=0
                 WHERE id=?""", (eid,))
    c.commit(); c.close()
    log(f"Cancelled: {r['name']}")
    return jsonify({"success": True})

# User + Admin: resubmit
@app.route("/api/items/<int:eid>/resubmit", methods=["POST"])
@login_required
def api_resubmit(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone()
    if not r: c.close(); return jsonify({"error":"Not found"}), 404

    magnet = r["magnet"]
    name   = r["name"] or magnet_name(magnet) or "Unnamed"
    existing = None
    if r["file_path"]:
        cand = DOWNLOAD_DIR / r["file_path"]
        if cand.is_file(): existing = cand
    if not existing:
        existing = find_file_by_name(name)

    new_key = uuid.uuid4().hex[:16].upper()
    reused = False
    if existing:
        try: rel = str(existing.relative_to(DOWNLOAD_DIR))
        except ValueError: rel = str(existing)
        c.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, "
            "file_path, size_bytes, added_by) VALUES (?,?,?,?,?,?,?)",
            (new_key, magnet, name, datetime.now().isoformat(),
             rel, existing.stat().st_size, session.get("username","user")))
        reused = True
    else:
        t = tx_add(magnet)
        tid = t.get("id") if t else None
        new_name = (t.get("name") if t else None) or name
        c.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, "
            "transmission_id, added_by) VALUES (?,?,?,?,?,?)",
            (new_key, magnet, new_name, datetime.now().isoformat(),
             tid, session.get("username","user")))
        name = new_name

    try:
        c.commit()
        new_id = c.execute("SELECT last_insert_rowid()").fetchone()[0]
    except sqlite3.IntegrityError:
        c.close(); return jsonify({"error":"Insert failed"}), 400
    c.close()
    log(f"Resubmit: {name} → new entry {new_id} (reused={reused}) "
        f"by {session.get('username')}")
    return jsonify({"success":True, "new_entry_id":new_id,
                    "reused_file":reused, "name":name})

# Admin only: delete variants
@app.route("/api/items/<int:eid>/delete-torrent", methods=["DELETE"])
@admin_required
def api_del_torrent(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone()
    if not r: c.close(); return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]:
        tx_remove(r["transmission_id"], delete_local=False)
    c.execute("""UPDATE torrents SET torrent_removed=1, transmission_id=NULL
                 WHERE id=?""", (eid,))
    c.commit(); c.close()
    log(f"Delete torrent: {r['name']} (by {session.get('username')})")
    return jsonify({"success":True})

@app.route("/api/items/<int:eid>/delete-file", methods=["DELETE"])
@admin_required
def api_del_file(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone()
    if not r: c.close(); return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]: tx_stop(r["transmission_id"])
    fp = r["file_path"]
    if fp:
        # Only unlink if no other entry references this file
        others = c.execute(
            "SELECT COUNT(*) FROM torrents WHERE file_path=? AND id!=? AND file_deleted=0",
            (fp, eid)).fetchone()[0]
        if others == 0:
            safe_unlink(DOWNLOAD_DIR / fp)
    c.execute("""UPDATE torrents SET file_deleted=1, file_path=NULL, size_bytes=0
                 WHERE id=?""", (eid,))
    c.commit(); c.close()
    log(f"Delete file: {r['name']} (by {session.get('username')})")
    return jsonify({"success":True})

@app.route("/api/items/<int:eid>/delete-entry", methods=["DELETE"])
@admin_required
def api_del_entry(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone()
    if not r: c.close(); return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]: tx_remove(r["transmission_id"], delete_local=False)
    fp = r["file_path"]
    c.execute("DELETE FROM torrents WHERE id=?", (eid,))
    if fp:
        others = c.execute(
            "SELECT COUNT(*) FROM torrents WHERE file_path=? AND file_deleted=0",
            (fp,)).fetchone()[0]
        if others == 0:
            safe_unlink(DOWNLOAD_DIR / fp)
    c.commit(); c.close()
    log(f"Delete entry: {r['name']} (by {session.get('username')})")
    return jsonify({"success":True})

# Admin: logs
@app.route("/api/logs")
@admin_required
def api_logs():
    lines = min(2000, max(10, int(request.args.get("lines", 500))))
    level = (request.args.get("level") or "").upper()
    out = []
    files = sorted(LOG_DIR.glob("app.log*"), reverse=True)
    for f in files:
        try:
            with open(f, "r", errors="ignore") as fh:
                for line in fh:
                    if level and f"[{level}]" not in line: continue
                    out.append(line.rstrip())
        except Exception: pass
        if len(out) >= lines: break
    return jsonify({"logs": out[-lines:]})

# ---------------- Video streaming ----------------
def _mime(p: Path):
    m, _ = mimetypes.guess_type(str(p))
    if m: return m
    return {".mp4":"video/mp4", ".mkv":"video/x-matroska"}.get(p.suffix.lower(),
                                                              "application/octet-stream")

def _stream_range(p: Path, mime: str):
    size = p.stat().st_size
    rng = request.headers.get("Range")
    start, end, status = 0, size - 1, 200
    if rng:
        try:
            a, _, b = rng.replace("bytes=","").partition("-")
            if a: start = int(a)
            if b: end = int(b)
            if start > end or start >= size:
                return Response(status=416, headers={"Content-Range": f"bytes */{size}"})
            end = min(end, size - 1); status = 206
        except ValueError: pass
    length = end - start + 1
    chunk = 1024 * 1024
    def gen():
        with open(p, "rb") as f:
            f.seek(start); rem = length
            while rem > 0:
                buf = f.read(min(chunk, rem))
                if not buf: break
                rem -= len(buf); yield buf
    headers = {
        "Content-Type": mime, "Accept-Ranges":"bytes",
        "Content-Length": str(length),
        "Content-Disposition": f'inline; filename="{p.name}"',
        "Cache-Control": "no-store",
    }
    if status == 206:
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    return Response(gen(), status=status, headers=headers, direct_passthrough=True)

@app.route("/stream/<int:eid>")
@login_required
def stream_video(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone(); c.close()
    if not r or not r["file_path"]: abort(404)
    full = DOWNLOAD_DIR / r["file_path"]
    if not full.is_file(): abort(404)
    mime = _mime(full)
    if request.args.get("mode") == "basic":
        return send_file(str(full), mimetype=mime, conditional=True)
    return _stream_range(full, mime)

@app.route("/download/<int:eid>")
@login_required
def download_video(eid):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (eid,)).fetchone(); c.close()
    if not r or not r["file_path"]: abort(404)
    full = DOWNLOAD_DIR / r["file_path"]
    if not full.is_file(): abort(404)
    return send_file(str(full), as_attachment=True, download_name=full.name)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

# Inject placeholder
python3 - "$APP_DIR/app.py" "$DOWNLOAD_DIR" <<'PYEOF'
import sys
p, d = sys.argv[1], sys.argv[2]
open(p,"w").write(open(p).read().replace("__DOWNLOAD_DIR__", d))
PYEOF

# ------------------------------------------------------------
# [5/8] Templates
# ------------------------------------------------------------
cat > "$APP_DIR/templates/login.html" <<'HTML'
<!DOCTYPE html><html><head><meta charset="utf-8"><title>Login</title>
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
<input name="username" placeholder="Username" required>
<input name="password" type="password" placeholder="Password" required>
<button type="submit">Login</button>
</form></div></body></html>
HTML

cat > "$APP_DIR/templates/dashboard.html" <<'HTML'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<title>Transmission Dashboard</title>
<style>
*{box-sizing:border-box}
body{font-family:system-ui,sans-serif;margin:0;padding:16px;background:#111;color:#eee}
h1{margin:0;font-size:20px}
.topbar{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
.meta{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-bottom:16px}
.meta-card{background:#1c1c1c;padding:10px 14px;border-radius:8px}
.meta-card .label{font-size:11px;color:#aaa;text-transform:uppercase;letter-spacing:.5px}
.meta-card .value{font-size:18px;font-weight:600;margin-top:2px}
.meta-card .sub{font-size:11px;color:#888;margin-top:2px}
.mini-bar{height:4px;background:#333;border-radius:2px;overflow:hidden;margin-top:6px}
.mini-bar>div{height:100%;background:#4ade80}
.add-form{display:flex;gap:8px;margin-bottom:14px}
.add-form input{flex:1;padding:9px;background:#222;color:#eee;border:1px solid #333;border-radius:6px}
button{background:#333;color:#eee;border:1px solid #444;padding:5px 9px;border-radius:5px;
       cursor:pointer;font-size:12px}
button:hover{background:#444}
button.primary{background:#2563eb;border-color:#2563eb}
button.danger{background:#b91c1c;border-color:#b91c1c}
button.warn{background:#ca8a04;border-color:#ca8a04}
table{width:100%;border-collapse:collapse;background:#181818;border-radius:8px;overflow:hidden}
th,td{padding:8px 10px;text-align:left;border-bottom:1px solid #2a2a2a;font-size:13px;vertical-align:middle}
th{background:#222;font-weight:500;position:sticky;top:0}
.prog-wrap{display:flex;flex-direction:column;gap:4px;min-width:150px}
.prog-row{display:flex;align-items:center;gap:6px}
.prog-label{font-size:10px;color:#aaa;width:14px}
.bar{flex:1;height:7px;background:#333;border-radius:4px;overflow:hidden}
.bar>div{height:100%;transition:width .3s}
.dl-fill{background:#4ade80}.ul-fill{background:#60a5fa}
.prog-val{font-size:11px;color:#bbb;width:38px;text-align:right}
.status{padding:2px 7px;border-radius:4px;font-size:11px;font-weight:500;white-space:nowrap}
.st-downloading{background:#2563eb}.st-seeding{background:#16a34a}
.st-paused,.st-stopped{background:#444}
.st-completed{background:#16a34a}
.st-uploading{background:#0891b2}.st-uploaded{background:#059669}
.st-upload_failed{background:#b91c1c}
.st-deleted,.st-torrent_removed,.st-cancelled{background:#7f1d1d}
.st-unknown,.st-checking,.st-queued{background:#ca8a04}
.st-not_added,.st-not_found{background:#374151}
.actions{display:flex;flex-wrap:wrap;gap:4px}
.modal-backdrop{display:none;position:fixed;inset:0;background:rgba(0,0,0,.85);
                align-items:center;justify-content:center;z-index:100}
.modal-backdrop.open{display:flex}
.modal{background:#1c1c1c;border-radius:10px;padding:16px;width:min(900px,95vw);
       max-height:90vh;display:flex;flex-direction:column;gap:10px}
.modal video{width:100%;max-height:70vh;background:#000;border-radius:6px}
.modal .close{align-self:flex-end}
.modal pre{background:#0a0a0a;color:#c0c0c0;padding:12px;border-radius:6px;
           overflow:auto;font-size:11px;line-height:1.4;max-height:70vh;white-space:pre-wrap}
.pagination{display:flex;gap:8px;align-items:center;margin-top:12px}
.tag{font-size:10px;background:#333;padding:2px 6px;border-radius:3px;color:#aaa;margin-left:4px}
</style></head><body>

<div class="topbar">
  <h1>Transmission Dashboard</h1>
  <div>
    <span style="margin-right:10px">{{ current_user }} <span class="tag">{{ current_role }}</span></span>
    {% if is_admin %}
      <button onclick="openLogs()" style="margin-right:8px">📋 Logs</button>
    {% endif %}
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
    <div style="display:flex;gap:12px">
      <a id="downloadLink" href="#" style="color:#93c5fd">Download</a>
      <a id="basicLink" href="#" style="color:#93c5fd;font-size:12px">Basic stream</a>
    </div>
  </div>
</div>

<div class="modal-backdrop" id="logsModal">
  <div class="modal">
    <button class="close" onclick="closeLogs()">✕ Close</button>
    <div style="display:flex;gap:8px;align-items:center;margin-bottom:6px">
      <strong>Application logs</strong>
      <select id="logLevel" onchange="refreshLogs()" style="background:#222;color:#eee;border:1px solid #333;border-radius:4px;padding:4px">
        <option value="">All levels</option>
        <option value="INFO">INFO</option>
        <option value="WARNING">WARNING</option>
        <option value="ERROR">ERROR</option>
      </select>
      <button onclick="refreshLogs()">Refresh</button>
      <span style="color:#888;font-size:12px">last 7 days</span>
    </div>
    <pre id="logContent">Loading...</pre>
  </div>
</div>

<script>
const IS_ADMIN = {{ 'true' if is_admin else 'false' }};
const STATUS_LABEL = {
  "paused":"Paused","downloading":"Downloading","seeding":"Seeding",
  "checking":"Checking","queued":"Queued","completed":"Completed",
  "uploading":"Uploading","uploaded":"Uploaded","upload_failed":"Upload failed",
  "cancelled":"Cancelled","file_deleted":"File deleted",
  "torrent_removed":"Removed","not_added":"Not added",
  "not_found":"Not found","unknown":"Unknown",
};
function fmtBytes(n){ if(!n) return "0 B"; const u=["B","KB","MB","GB","TB"]; let i=0;
  while(n>=1024 && i<u.length-1){n/=1024;i++;} return n.toFixed(2)+" "+u[i]; }
function fmtSpeed(n){ return fmtBytes(n||0)+"/s"; }
function esc(s){ return String(s).replace(/[&<>"']/g,c=>({
  "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c])); }

function computeStatus(t){
  if(t.upload_status === "completed") return "uploaded";
  if(t.upload_status === "uploading") return "uploading";
  if(t.upload_status === "failed")    return "upload_failed";
  if(t.file_deleted && t.torrent_removed) return "cancelled";
  if(t.file_deleted) return "file_deleted";
  if(t.torrent_removed) return "completed";
  if(t.download_progress >= 100) return "completed";
  return (t.download_status || "unknown");
}

async function refreshMeta(){
  try{
    const m = await fetch("/api/metadata").then(r=>r.json());
    const d=m.disk||{}, r=m.ram||{}, c=m.cpu||{};
    document.getElementById("meta").innerHTML = `
      <div class="meta-card"><div class="label">Disk</div>
        <div class="value">${d.used_gb||0} / ${d.total_gb||0} GB</div>
        <div class="sub">${d.percent||0}%</div>
        <div class="mini-bar"><div style="width:${d.percent||0}%"></div></div></div>
      <div class="meta-card"><div class="label">Downloads dir</div>
        <div class="value">${m.downloads_gb||0} GB</div>
        <div class="sub">${m.active||0} active</div></div>
      <div class="meta-card"><div class="label">Download</div>
        <div class="value" style="color:#4ade80">${fmtSpeed(m.download_speed)}</div></div>
      <div class="meta-card"><div class="label">Upload</div>
        <div class="value" style="color:#60a5fa">${fmtSpeed(m.upload_speed)}</div></div>
      <div class="meta-card"><div class="label">RAM</div>
        <div class="value">${r.used_gb||0} / ${r.total_gb||0} GB</div>
        <div class="sub">${r.percent||0}%</div>
        <div class="mini-bar"><div style="width:${r.percent||0}%;background:#a78bfa"></div></div></div>
      <div class="meta-card"><div class="label">CPU</div>
        <div class="value">${c.percent!=null?c.percent+"%":"-"}</div>
        <div class="sub">load ${c.load!=null?c.load:"-"}</div></div>`;
  }catch(e){}
}

let currentPage=1, totalPages=1;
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

      let actions = "";
      if(t.has_local_file){
        actions += `<button class="primary" onclick="play(${t.id},'${esc(name).replace(/'/g,"\\'")}')">▶ Play</button>`;
        actions += `<a href="/download/${t.id}" style="display:inline-block;background:#333;color:#eee;border:1px solid #444;padding:5px 9px;border-radius:5px;font-size:12px;text-decoration:none">⬇</a>`;
      }
      if(t.gofile_url){
        actions += `<a href="${esc(t.gofile_url)}" target="_blank" style="display:inline-block;background:#059669;color:#fff;padding:5px 9px;border-radius:5px;font-size:12px;text-decoration:none">GoFile</a>`;
      }
      // Everyone: resubmit + cancel (for incomplete)
      actions += `<button onclick="act('resubmit',${t.id})" title="Re-run: reuse file if present, else re-download">↻ Resubmit</button>`;
      if(!(t.file_deleted && t.torrent_removed)){
        actions += `<button class="danger" onclick="cancel(${t.id})" title="Remove torrent + part file">✕ Cancel</button>`;
      }
      // Admin only: pause/resume + delete variants
      if(IS_ADMIN){
        if(t.can_pause) actions += `<button onclick="act('pause',${t.id})">⏸</button>`;
        if(t.can_resume) actions += `<button onclick="act('resume',${t.id})">▶</button>`;
        actions += `<button class="warn" onclick="del('delete-torrent',${t.id})" title="Remove from Transmission, keep file">🗑 Torrent</button>`;
        actions += `<button class="warn" onclick="del('delete-file',${t.id})" title="Delete file only">🗑 File</button>`;
        actions += `<button class="danger" onclick="del('delete-entry',${t.id})" title="Delete DB entry">🗑 Entry</button>`;
      }
      return `<tr>
        <td><div style="font-weight:500">${esc(name)}</div>
            ${t.unique_key?`<div class="tag">${esc(t.unique_key)}</div>`:""}
            ${t.upload_error?`<div style="color:#f87171;font-size:11px;margin-top:2px">${esc(t.upload_error)}</div>`:""}</td>
        <td><span class="status st-${status}">${STATUS_LABEL[status]||status}</span></td>
        <td><div class="prog-wrap">
          <div class="prog-row"><span class="prog-label">↓</span>
            <div class="bar"><div class="dl-fill" style="width:${dlPct}%"></div></div>
            <span class="prog-val">${dlPct.toFixed(0)}%</span></div>
          <div class="prog-row"><span class="prog-label">↑</span>
            <div class="bar"><div class="ul-fill" style="width:${ulPct}%"></div></div>
            <span class="prog-val">${ulPct.toFixed(0)}%</span></div>
        </div></td>
        <td>${fmtBytes(size)}</td>
        <td>${speed}</td>
        <td><div class="actions">${actions}</div></td>
      </tr>`;
    }).join("");
    document.getElementById("list").innerHTML = rows ||
      '<tr><td colspan="6" style="text-align:center;padding:24px;color:#666">No torrents</td></tr>';
    renderPagination();
  }catch(e){}
}

function renderPagination(){
  const el = document.getElementById("pagination");
  if(totalPages<=1){ el.innerHTML=""; return; }
  el.innerHTML = `
    <button ${currentPage<=1?"disabled":""} onclick="refreshItems(${currentPage-1})">← Prev</button>
    <span>Page ${currentPage} / ${totalPages}</span>
    <button ${currentPage>=totalPages?"disabled":""} onclick="refreshItems(${currentPage+1})">Next →</button>`;
}

async function act(action, id){
  const r = await fetch(`/api/items/${id}/${action}`, {method:"POST"}).then(r=>r.json());
  if(r.error) alert(r.error);
  refreshItems(); refreshMeta();
}

async function del(action, id){
  const msgs = {
    "delete-torrent":"Remove torrent from Transmission? File stays.",
    "delete-file":"Delete the file from disk?",
    "delete-entry":"Delete DB entry? Also removes torrent and (if last reference) the file.",
  };
  if(!confirm(msgs[action]||"Delete?")) return;
  const r = await fetch(`/api/items/${id}/${action}`, {method:"DELETE"}).then(r=>r.json());
  if(r.error) alert(r.error);
  refreshItems(); refreshMeta();
}

async function cancel(id){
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
    method:"POST", headers:{"Content-Type":"application/json"},
    body: JSON.stringify({magnet:url})
  }).then(r=>r.json());
  if(r.error) alert(r.error);
  else { document.getElementById("addUrl").value=""; refreshItems(1); }
}

function play(id, name){
  const v = document.getElementById("videoPlayer");
  v.src = `/stream/${id}`;
  document.getElementById("downloadLink").href = `/download/${id}`;
  document.getElementById("basicLink").href = `/stream/${id}?mode=basic`;
  document.getElementById("videoTitle").textContent = name||"";
  document.getElementById("videoModal").classList.add("open");
  v.play().catch(()=>{});
}
function closeVideo(){
  const v = document.getElementById("videoPlayer");
  v.pause(); v.removeAttribute("src"); v.load();
  document.getElementById("videoModal").classList.remove("open");
}

async function refreshLogs(){
  const level = document.getElementById("logLevel").value;
  const el = document.getElementById("logContent");
  el.textContent = "Loading...";
  try{
    const r = await fetch(`/api/logs?lines=500&level=${level}`).then(r=>r.json());
    el.textContent = (r.logs||[]).join("\n") || "(no logs)";
    el.scrollTop = el.scrollHeight;
  }catch(e){ el.textContent = "Failed to load logs."; }
}
function openLogs(){ document.getElementById("logsModal").classList.add("open"); refreshLogs(); }
function closeLogs(){ document.getElementById("logsModal").classList.remove("open"); }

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
Environment="MAX_DIR_GB=$MAX_DOWNLOAD_SIZE_GB"
Environment="MAX_TORRENT_GB=$MAX_TORRENT_SIZE_GB"
Environment="MAX_QUEUE=$MAX_QUEUE_SIZE"
Environment="LOG_DIR=$LOG_DIR"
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
systemctl is-active --quiet transmission-dashboard || {
    systemctl status transmission-dashboard --no-pager >&2; exit 1;
}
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
    apt-get update && apt-get install -y cloudflared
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
echo " Limits:         dir=${MAX_DOWNLOAD_SIZE_GB}GB  per-torrent=${MAX_TORRENT_SIZE_GB}GB  queue=${MAX_QUEUE_SIZE}"
echo " Transmission:   http://127.0.0.1:9091  ($TX_SERVICE)"
echo " Dashboard:      http://127.0.0.1:5000  (transmission-dashboard)"
[[ -n "$PUBLIC_URL" ]] && echo " Public URL:     $PUBLIC_URL" \
                       || echo " Public URL:     (check /tmp/cloudflared.log)"
echo
echo " Logins:         admin / admin123   |   user / user123"
echo " Logs:           $LOG_DIR  (daily rotation, 7-day retention)"
echo "============================================================"
