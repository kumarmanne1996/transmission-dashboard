#!/bin/bash
# ============================================================
# Transmission Dashboard — Ubuntu (enhanced)
# Usage:
#   sudo bash setup-all.sh
#   sudo TARGET_USER=ubuntu bash setup-all.sh
#
# UPDATED — Fixes applied:
#   1. Non-admin users can add torrents from text box; play button hidden for user
#   2. GoFile link shows full clickable URL (not button)
#   3. Header shows system-wide up/down speeds (psutil), not torrent-only
#   4. Completed downloads stay at 100% progress (not 0%)
#   5. Filenames with "movierulz" before "-" are truncated (display + disk rename)
#   6. Total bandwidth (upload+download consolidated) shown next to down/up/RAM
# ============================================================
set -euo pipefail

. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) ;;
    *) echo "Ubuntu/Debian only." >&2; exit 1 ;;
esac

if [[ -z "${TARGET_USER:-}" ]]; then
    for u in ubuntu kumar opc; do
        if id "$u" >/dev/null 2>&1; then TARGET_USER="$u"; break; fi
    done
fi
: "${TARGET_USER:?Set TARGET_USER=<login-user>}"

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
echo "Target user:    $TARGET_USER ($USER_HOME)"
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
rm -f /tmp/cloudflared.log 2>/dev/null || true
for legacy in /var/lib/transmission-daemon/downloads /var/lib/transmission-daemon/incomplete; do
    [[ -d "$legacy" ]] && rm -rf "$legacy" 2>/dev/null || true
done
mkdir -p "$DOWNLOAD_DIR" "$LOG_DIR"
if [[ -d "$DOWNLOADS_PARENT" ]]; then
    find "$DOWNLOADS_PARENT" -mindepth 1 -maxdepth 1 \
        ! -name "torrent_downloads" -exec rm -rf {} + 2>/dev/null || true
fi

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
# [2/8] Configure Transmission — RPC localhost only
# ------------------------------------------------------------
echo "=== [2/8] Configuring Transmission (internal RPC only) ==="

TX_SERVICE=""
for svc in transmission-daemon transmission; do
    if systemctl cat "${svc}.service" >/dev/null 2>&1; then TX_SERVICE="$svc"; break; fi
done
[[ -z "$TX_SERVICE" ]] && { echo "ERROR: no Transmission unit." >&2; exit 1; }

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
        python3 - "$f" "$DOWNLOAD_DIR" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1])); d["download-dir"] = sys.argv[2]
    json.dump(d, open(sys.argv[1], "w"))
except Exception: pass
PY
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
    "rpc-bind-address": "127.0.0.1",
    "rpc-authentication-required": False,
    "rpc-username": "", "rpc-password": "",
    "rpc-whitelist-enabled": True,
    "rpc-whitelist": "127.0.0.1",
    "rpc-host-whitelist-enabled": False,
    "rpc-host-whitelist": "*",
    "download-dir": dl,
    "incomplete-dir-enabled": False,
    "umask": 0,
    "download-queue-enabled": True,
    "download-queue-size": qsz,
    "seed-queue-enabled": True,
    "seed-queue-size": qsz,
    "seedRatioLimited": True,
    "seedRatioLimit": 0,
    "idle-seeding-limit": 1,
    "idle-seeding-limit-enabled": True,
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
systemctl start "$TX_SERVICE"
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
import os, json, uuid, sqlite3, time, threading, subprocess, mimetypes, logging
import urllib.request, urllib.error, urllib.parse
from pathlib import Path
from datetime import datetime
from functools import wraps
from logging.handlers import TimedRotatingFileHandler

import requests
from requests_toolbelt import MultipartEncoder, MultipartEncoderMonitor
from flask import (
    Flask, render_template, request, jsonify,
    redirect, url_for, session, send_file, abort, Response,
)

# ─── FIX #3: psutil for system-wide network + RAM ───
try:
    import psutil
    _PSUTIL_OK = True
except ImportError:
    psutil = None
    _PSUTIL_OK = False

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "change-me-in-production")

DOWNLOAD_DIR = Path(os.environ.get("DOWNLOAD_DIR", "__DOWNLOAD_DIR__"))
DB_PATH      = Path(__file__).parent / "dashboard.db"
LOG_DIR      = Path(os.environ.get("LOG_DIR", "/var/log/transmission-dashboard"))
LOG_DIR.mkdir(parents=True, exist_ok=True)

MAX_DOWNLOAD_SIZE_GB = int(os.environ.get("MAX_DIR_GB", "50"))
MAX_TORRENT_SIZE_GB  = int(os.environ.get("MAX_TORRENT_GB", "50"))
MAX_QUEUE_SIZE       = int(os.environ.get("MAX_QUEUE", "50"))
TRANSMISSION_RPC     = os.environ.get("TRANSMISSION_RPC", "http://127.0.0.1:9091/transmission/rpc")
GOFILE_API           = "https://upload.gofile.io/uploadFile"
VIDEO_EXTS           = (".mp4", ".mkv", ".webm", ".m4v")

USERS = {
    "admin": {"password": os.environ.get("ADMIN_PASS", "admin123"), "role": "admin"},
    "user":  {"password": os.environ.get("USER_PASS",  "user123"),  "role": "user"},
}

handler = TimedRotatingFileHandler(
    str(LOG_DIR / "app.log"), when="midnight", backupCount=7, encoding="utf-8",
)
handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(message)s"))
logger = logging.getLogger("dashboard")
logger.setLevel(logging.INFO)
logger.addHandler(handler)
_sh = logging.StreamHandler()
_sh.setFormatter(handler.formatter)
logger.addHandler(_sh)

def log(msg, level="info"):
    getattr(logger, level)(msg)

# ─── FIX #6: filename cleanup helper ───
def clean_movierulz_name(name):
    """
    If 'movierulz' appears before a '-', drop everything up to and
    including that '-'.  Example: 'movierulz-Movie.mkv' -> 'Movie.mkv'
    """
    if not name:
        return name
    idx = name.lower().find("movierulz")
    if idx == -1:
        return name
    dash = name.find("-", idx)
    if dash == -1:
        return name
    cleaned = name[dash + 1:].strip()
    return cleaned or name

# ─── FIX #3: system-wide network rate tracker ───
_net_lock = threading.Lock()
_net_prev = None
if _PSUTIL_OK:
    try:
        _c0 = psutil.net_io_counters()
        _net_prev = {"t": time.time(), "sent": _c0.bytes_sent, "recv": _c0.bytes_recv}
    except Exception:
        _net_prev = None

def system_net_rates():
    """Return (upload_bps, download_bps) for the entire system."""
    global _net_prev
    if not _PSUTIL_OK or _net_prev is None:
        return 0, 0
    try:
        with _net_lock:
            cur = psutil.net_io_counters()
            now = time.time()
            dt = max(now - _net_prev["t"], 1e-6)
            up   = int((cur.bytes_sent - _net_prev["sent"]) / dt)
            down = int((cur.bytes_recv - _net_prev["recv"]) / dt)
            _net_prev.update({"t": now, "sent": cur.bytes_sent, "recv": cur.bytes_recv})
            return up, down
    except Exception as e:
        log(f"system_net_rates: {e}", "error")
        return 0, 0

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
        log(f"live_torrents failed: {e}", "error"); return {}

def tx_add(magnet):
    try:
        r = _rpc("torrent-add", {"filename": magnet})
        a = r.get("arguments", {})
        return a.get("torrent-added") or a.get("torrent-duplicate")
    except Exception as e:
        log(f"tx_add failed: {e}", "error"); return None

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
    c = sqlite3.connect(DB_PATH); c.row_factory = sqlite3.Row; return c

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
            upload_speed INTEGER DEFAULT 0,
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

def get_row(entry_id):
    c = db(); r = c.execute("SELECT * FROM torrents WHERE id=?", (entry_id,)).fetchone(); c.close()
    return r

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
        if session.get("role") != "admin": return jsonify({"error":"Admin only"}), 403
        return f(*a, **k)
    return d

@app.context_processor
def inject_ctx():
    return {"current_user": session.get("username"),
            "current_role": session.get("role"),
            "is_admin": session.get("role") == "admin"}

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
        if full.is_file() and full.stat().st_size > 0: return full
    return None

def find_file_by_name(name):
    if not name or not DOWNLOAD_DIR.is_dir(): return None
    lname = name.lower()
    base = lname.rsplit(".",1)[0] if "." in lname else lname
    for p in DOWNLOAD_DIR.rglob("*"):
        if not p.is_file(): continue
        pn = p.name.lower()
        if pn == lname or pn.rsplit(".",1)[0] == base: return p
    return None

# ---------------- GoFile upload ----------------
def upload_gofile(path: Path, on_progress=None):
    last_bytes, last_time = 0, time.time()
    with open(path, "rb") as fh:
        enc = MultipartEncoder(fields={"file": (path.name, fh, "application/octet-stream")})
        def cb(mon):
            nonlocal last_bytes, last_time
            now = time.time()
            pct = min(99, int(mon.bytes_read / mon.len * 100)) if mon.len else 0
            dt = now - last_time
            speed = None
            if dt >= 0.4:
                speed = int((mon.bytes_read - last_bytes) / dt)
                last_bytes, last_time = mon.bytes_read, now
            if on_progress: on_progress(pct, speed)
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

# ---------------- Worker: auto-remove at 100% ----------------
def auto_remove_worker():
    while True:
        try:
            c = db()
            rows = c.execute(
                "SELECT id, name, transmission_id FROM torrents "
                "WHERE transmission_id IS NOT NULL AND torrent_removed = 0"
            ).fetchall(); c.close()
            if rows:
                live = live_torrents()
                for r in rows:
                    t = live.get(r["transmission_id"])
                    if not t: continue
                    size = t.get("totalSize", 0) or 0
                    pct  = t.get("percentDone", 0) or 0
                    st   = t.get("status", 0)

                    if size > MAX_TORRENT_SIZE_GB * 1024**3:
                        log(f"Reject oversized: {r['name']} ({size/1024**3:.1f}GB)", "warning")
                        tx_remove(r["transmission_id"], delete_local=True)
                        upd(r["id"], transmission_id=None, torrent_removed=1,
                            file_deleted=1, upload_status="failed",
                            upload_error=f"Too large ({size/1024**3:.1f}GB)")
                        continue

                    if pct >= 0.999 and st != 4:
                        v = find_video_in_torrent(t)
                        if v:
                            # ─── FIX #5: rename file on disk if movierulz pattern ───
                            new_v = v
                            cleaned_fn = clean_movierulz_name(v.name)
                            if cleaned_fn != v.name:
                                candidate = v.with_name(cleaned_fn)
                                if not candidate.exists():
                                    try:
                                        v.rename(candidate)
                                        log(f"Renamed: {v.name} → {cleaned_fn}")
                                        new_v = candidate
                                    except OSError as e:
                                        log(f"Rename failed: {e}", "warning")
                                else:
                                    log(f"Rename skipped (exists): {cleaned_fn}", "warning")

                            try: rel = str(new_v.relative_to(DOWNLOAD_DIR))
                            except ValueError: rel = str(new_v)

                            # ─── FIX #5: also clean DB name to stay in sync ───
                            db_name = clean_movierulz_name(r["name"] or "")
                            upd(r["id"], file_path=rel,
                                size_bytes=new_v.stat().st_size,
                                torrent_removed=1, transmission_id=None,
                                upload_status="not_started",
                                name=(db_name or r["name"]))
                        else:
                            upd(r["id"], torrent_removed=1, transmission_id=None)
                        tx_remove(r["transmission_id"], delete_local=False)
                        log(f"Auto-removed completed torrent: {r['name']}")
        except Exception as e:
            log(f"auto_remove_worker: {e}", "error")
        time.sleep(3)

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
                """).fetchone(); c.close()
                if not row: continue

                fp = DOWNLOAD_DIR / row["file_path"]
                if not fp.is_file():
                    upd(row["id"], upload_status="failed", upload_error="File missing")
                    continue

                upd(row["id"], upload_status="uploading", upload_progress=0,
                    upload_speed=0, upload_error=None, size_bytes=fp.stat().st_size)
                log(f"Upload start: {row['name']}")

                def cb(pct, speed):
                    fields = {"upload_progress": pct}
                    if speed is not None: fields["upload_speed"] = speed
                    upd(row["id"], **fields)

                try:
                    res = upload_gofile(fp, on_progress=cb)
                    current = get_row(row["id"])
                    if current and current["upload_status"] == "cancelled":
                        log(f"Upload finished but entry cancelled: {row['name']}", "warning")
                    else:
                        upd(row["id"], upload_status="completed",
                            upload_progress=100, upload_speed=0, gofile_url=res["link"])
                        log(f"Upload complete: {row['name']} → {res['link']}")
                except Exception as e:
                    current = get_row(row["id"])
                    if not (current and current["upload_status"] == "cancelled"):
                        upd(row["id"], upload_status="failed",
                            upload_error=str(e)[:500], upload_progress=0, upload_speed=0)
                        log(f"Upload failed: {row['name']} — {e}", "error")
            finally:
                _upload_lock.release()
        except Exception as e:
            log(f"upload_worker: {e}", "error")
        time.sleep(15)

threading.Thread(target=upload_worker, daemon=True).start()

# ---------------- Worker: 50 GB cap ----------------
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
                    for _, size, full, rel in files:
                        if total <= cap: break
                        if safe_unlink(full):
                            total -= size
                            c = db()
                            c.execute("""UPDATE torrents SET file_deleted=1,
                                         file_path=NULL, size_bytes=0
                                         WHERE file_path=?""", (rel,))
                            c.commit(); c.close()
                            log(f"Cap cleanup: {rel}")
        except Exception as e:
            log(f"cap_worker: {e}", "error")
        time.sleep(60)

threading.Thread(target=cap_worker, daemon=True).start()

# ---------------- Worker: log cleanup (7 days) ----------------
def log_cleanup_worker():
    while True:
        try:
            cutoff = time.time() - 7 * 86400
            for f in LOG_DIR.glob("app.log*"):
                try:
                    if f.stat().st_mtime < cutoff:
                        f.unlink()
                        log(f"Removed old log: {f.name}")
                except OSError: pass
        except Exception: pass
        time.sleep(3600)

threading.Thread(target=log_cleanup_worker, daemon=True).start()

# ---------------- Metadata ----------------
def get_metadata():
    import shutil
    d = shutil.disk_usage("/")
    meta = {
        "disk": {"total_gb": round(d.total/1024**3,2),
                 "used_gb":  round(d.used /1024**3,2),
                 "percent":  round(d.used / d.total * 100,1)},
        "downloads_gb":  round(dir_size_bytes()/1024**3,2),
        "max_dir_gb":    MAX_DOWNLOAD_SIZE_GB,
        "download_speed": 0, "upload_speed": 0, "active": 0,
        "ram": {},
        "total_bandwidth_bytes": 0,
    }

    # ─── FIX #3: system-wide speeds (not torrent-only) ───
    try:
        sys_up, sys_down = system_net_rates()
        meta["upload_speed"]   = sys_up
        meta["download_speed"] = sys_down
    except Exception as e:
        log(f"system_net_rates failed: {e}", "error")

    # Active count still derived from Transmission
    try:
        for t in live_torrents().values():
            if t.get("status") in (3,4,6): meta["active"] += 1
    except Exception: pass

    # ─── FIX #6: cumulative total bandwidth (system-wide since boot) ───
    if _PSUTIL_OK:
        try:
            net = psutil.net_io_counters()
            meta["total_bandwidth_bytes"] = int(net.bytes_sent + net.bytes_recv)
        except Exception: pass

    # RAM
    try:
        if _PSUTIL_OK:
            m = psutil.virtual_memory()
            meta["ram"] = {"used_gb": round(m.used/1024**3,2),
                           "total_gb": round(m.total/1024**3,2),
                           "percent": m.percent}
        else:
            mem = {}
            for line in open("/proc/meminfo"):
                p = line.split()
                if len(p) >= 2: mem[p[0].rstrip(":")] = int(p[1])
            tot = mem.get("MemTotal",0)
            av = mem.get("MemAvailable", mem.get("MemFree",0))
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
    c = db(); rows = c.execute("SELECT * FROM torrents ORDER BY id DESC").fetchall(); c.close()

    items = []
    for row in rows:
        it = dict(row)

        # ─── FIX #6: clean display name (defence in depth for old entries) ───
        it["name"] = clean_movierulz_name(it.get("name") or "")

        tid = it.get("transmission_id")
        lt = live.get(tid) if tid else None
        it.update({"download_progress":0.0, "download_status":"not_added",
                   "download_rate":0, "upload_rate":0,
                   "total_size": it.get("size_bytes",0) or 0,
                   "can_pause":False, "can_resume":False,
                   "has_local_file":False})

        if it.get("file_deleted") and it.get("torrent_removed"):
            it["download_status"] = "cancelled"
        elif it.get("file_deleted"):
            it["download_status"] = "file_deleted"
        elif it.get("torrent_removed"):
            it["download_status"] = "completed"
            # ─── FIX #4: completed downloads stay at 100% ───
            it["download_progress"] = 100.0
        elif not tid:
            it["download_status"] = "not_added"
        elif lt:
            pct = float(lt.get("percentDone",0) or 0)
            it["download_progress"] = round(pct*100, 1)
            sc = lt.get("status",0)
            it["download_status"] = {0:"paused",1:"queued",2:"checking",
                                     3:"queued",4:"downloading",5:"queued",
                                     6:"seeding"}.get(sc,"unknown")
            it["download_rate"] = int(lt.get("rateDownload",0) or 0)
            it["upload_rate"]   = int(lt.get("rateUpload",  0) or 0)
            it["total_size"]    = int(lt.get("totalSize",0) or 0)
            it["can_pause"]     = sc in (3,4)
            it["can_resume"]    = sc == 0
        else:
            it["download_status"] = "not_found"

        fp = it.get("file_path")
        if fp and not it.get("file_deleted"):
            it["has_local_file"] = (DOWNLOAD_DIR / fp).is_file()

        gofile_speed = int(it.get("upload_speed", 0) or 0)
        it["effective_upload_rate"] = max(it["upload_rate"], gofile_speed)
        items.append(it)

    total = len(items)
    total_pages = max(1, (total + pp - 1) // pp)
    page = min(page, total_pages)
    start = (page - 1) * pp
    return jsonify({"items": items[start:start+pp], "page":page,
                    "per_page":pp, "total":total, "total_pages":total_pages})

# ─── FIX #1: non-admin users can add torrents ───
@app.route("/api/items/add", methods=["POST"])
@login_required                       # was: @admin_required
def api_add():
    data = request.get_json() or {}
    magnet = (data.get("magnet") or "").strip()
    if not magnet: return jsonify({"error":"Magnet required"}), 400

    c = db()
    active = c.execute(
        "SELECT COUNT(*) FROM torrents WHERE torrent_removed=0 AND file_deleted=0"
    ).fetchone()[0]; c.close()
    if active >= MAX_QUEUE_SIZE:
        return jsonify({"error": f"Queue full ({MAX_QUEUE_SIZE} active)"}), 400

    key = uuid.uuid4().hex[:16].upper()
    name = magnet_name(magnet) or "Unnamed"
    t = tx_add(magnet); tid = t.get("id") if t else None
    if t and t.get("name"): name = t["name"]
    elif tid:
        lt = live_torrents().get(tid)
        if lt and lt.get("name"): name = lt["name"]

    c = db()
    try:
        c.execute(
            "INSERT INTO torrents (unique_key, magnet, name, added_at, transmission_id, added_by) "
            "VALUES (?,?,?,?,?,?)",
            (key, magnet, name, datetime.now().isoformat(), tid, session.get("username","admin")))
        c.commit()
    except sqlite3.IntegrityError:
        c.close(); return jsonify({"error":"Duplicate"}), 400
    c.close()
    log(f"Added: {name} (key {key}) by {session.get('username')}")
    return jsonify({"success":True, "unique_key":key, "name":name})

@app.route("/api/items/<int:eid>/pause", methods=["POST"])
@admin_required
def api_pause(eid):
    r = get_row(eid)
    if not r or not r["transmission_id"]: return jsonify({"error":"Not found"}), 404
    return jsonify({"success": tx_stop(r["transmission_id"])})

@app.route("/api/items/<int:eid>/resume", methods=["POST"])
@admin_required
def api_resume(eid):
    r = get_row(eid)
    if not r or not r["transmission_id"]: return jsonify({"error":"Not found"}), 404
    return jsonify({"success": tx_start(r["transmission_id"])})

@app.route("/api/items/<int:eid>/cancel", methods=["POST"])
@login_required
def api_cancel(eid):
    r = get_row(eid)
    if not r: return jsonify({"error":"Not found"}), 404

    if r["transmission_id"]:
        tx_remove(r["transmission_id"], delete_local=True)

    if r["file_path"]:
        safe_unlink(DOWNLOAD_DIR / r["file_path"])

    c = db()
    c.execute("""UPDATE torrents SET upload_status='cancelled',
                 torrent_removed=1, file_deleted=1, transmission_id=NULL,
                 file_path=NULL, size_bytes=0, upload_speed=0 WHERE id=?""", (eid,))
    c.commit(); c.close()
    log(f"Cancelled: {r['name']} by {session.get('username')}")
    return jsonify({"success": True})

@app.route("/api/items/<int:eid>/resubmit", methods=["POST"])
@login_required
def api_resubmit(eid):
    r = get_row(eid)
    if not r: return jsonify({"error":"Not found"}), 404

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

    c = db()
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
        t = tx_add(magnet); tid = t.get("id") if t else None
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
    log(f"Resubmit: {name} → entry {new_id} (reused={reused}) by {session.get('username')}")
    return jsonify({"success":True, "new_entry_id":new_id,
                    "reused_file":reused, "name":name})

@app.route("/api/items/<int:eid>/delete-file", methods=["DELETE"])
@admin_required
def api_del_file(eid):
    r = get_row(eid)
    if not r: return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]: tx_stop(r["transmission_id"])
    fp = r["file_path"]
    if fp:
        c = db()
        others = c.execute(
            "SELECT COUNT(*) FROM torrents WHERE file_path=? AND id!=? AND file_deleted=0",
            (fp, eid)).fetchone()[0]; c.close()
        if others == 0:
            safe_unlink(DOWNLOAD_DIR / fp)
    upd(eid, file_deleted=1, file_path=None, size_bytes=0)
    log(f"Delete file: {r['name']} by {session.get('username')}")
    return jsonify({"success":True})

@app.route("/api/items/<int:eid>/delete-entry", methods=["DELETE"])
@admin_required
def api_del_entry(eid):
    r = get_row(eid)
    if not r: return jsonify({"error":"Not found"}), 404
    if r["transmission_id"]: tx_remove(r["transmission_id"], delete_local=False)
    fp = r["file_path"]
    c = db()
    c.execute("DELETE FROM torrents WHERE id=?", (eid,))
    if fp:
        others = c.execute(
            "SELECT COUNT(*) FROM torrents WHERE file_path=? AND file_deleted=0",
            (fp,)).fetchone()[0]
        if others == 0:
            safe_unlink(DOWNLOAD_DIR / fp)
    c.commit(); c.close()
    log(f"Delete entry: {r['name']} by {session.get('username')}")
    return jsonify({"success":True})

@app.route("/api/logs")
@admin_required
def api_logs():
    lines = min(2000, max(10, int(request.args.get("lines", 500))))
    level = (request.args.get("level") or "").upper()
    out = []
    files = sorted(LOG_DIR.glob("app.log*"), key=lambda p: p.stat().st_mtime, reverse=True)
    for f in files:
        try:
            with open(f, "r", errors="ignore") as fh:
                for line in fh:
                    if level and f"[{level}]" not in line: continue
                    out.append(line.rstrip())
        except Exception: pass
    return jsonify({"logs": out[-lines:]})

# ---------------- Video streaming ----------------
def guess_mime(p: Path):
    ext = p.suffix.lower()
    return {
        ".mp4": "video/mp4", ".m4v": "video/mp4",
        ".webm": "video/webm", ".mkv": "video/x-matroska",
    }.get(ext, mimetypes.guess_type(str(p))[0] or "application/octet-stream")

def stream_range(p: Path, mime: str):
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
        "Content-Type": mime,
        "Accept-Ranges": "bytes",
        "Content-Length": str(length),
        "Content-Disposition": f'inline; filename="{p.name}"',
        "Cache-Control": "no-store",
    }
    if status == 206:
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    return Response(gen(), status=status, headers=headers, direct_passthrough=True)

# ─── FIX #1: stream is admin-only (play button hidden from users) ───
@app.route("/stream/<int:eid>")
@admin_required                       # was: @login_required
def stream_video(eid):
    r = get_row(eid)
    if not r or not r["file_path"]: abort(404)
    full = DOWNLOAD_DIR / r["file_path"]
    if not full.is_file(): abort(404)

    mime = request.args.get("mime") or guess_mime(full)
    if request.args.get("mode") == "basic":
        return send_file(str(full), mimetype=mime, conditional=True)
    return stream_range(full, mime)

@app.route("/download/<int:eid>")
@login_required
def download_video(eid):
    r = get_row(eid)
    if not r or not r["file_path"]: abort(404)
    full = DOWNLOAD_DIR / r["file_path"]
    if not full.is_file(): abort(404)
    return send_file(str(full), as_attachment=True, download_name=full.name)

if __name__ == "__main__":
    app.run(host="127.0.0.1", port=5000, debug=False)
PYEOF

# ---- Safe placeholder replacement ----
python3 - "$APP_DIR/app.py" "$DOWNLOAD_DIR" <<'PYEOF'
import sys
p, d = sys.argv[1], sys.argv[2]
with open(p) as f:
    content = f.read()
with open(p, "w") as f:
    f.write(content.replace("__DOWNLOAD_DIR__", d))
PYEOF
[[ -s "$APP_DIR/app.py" ]] || { echo "ERROR: app.py empty after placeholder" >&2; exit 1; }
python3 -m py_compile "$APP_DIR/app.py" || { echo "ERROR: app.py syntax error" >&2; exit 1; }

# ------------------------------------------------------------
# [5/8] Templates
# ------------------------------------------------------------
cat > "$APP_DIR/templates/login.html" <<'HTML'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Login — Transmission Dashboard</title>
<style>
*{box-sizing:border-box}
body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;
     background:#0f1115;color:#e6e9ef;display:flex;align-items:center;
     justify-content:center;min-height:100vh;margin:0;padding:20px}
.card{background:#1a1d24;padding:36px 32px;border-radius:14px;width:360px;
      box-shadow:0 10px 40px rgba(0,0,0,.4);border:1px solid #262a33}
h1{margin:0 0 6px;font-size:20px;font-weight:600;color:#fff}
.sub{color:#8892a6;font-size:13px;margin-bottom:24px}
input{width:100%;padding:11px 14px;margin-bottom:14px;background:#0f1115;
      color:#e6e9ef;border:1px solid #2a2f3a;border-radius:8px;font-size:14px}
input:focus{outline:none;border-color:#3b82f6;box-shadow:0 0 0 3px rgba(59,130,246,.15)}
button{width:100%;padding:11px;background:#3b82f6;color:#fff;border:none;
       border-radius:8px;font-size:14px;font-weight:500;cursor:pointer}
button:hover{background:#2563eb}
.err{color:#f87171;background:rgba(248,113,113,.1);padding:10px 14px;
     border-radius:8px;margin-bottom:16px;font-size:13px;border:1px solid rgba(248,113,113,.3)}
</style></head><body>
<div class="card">
  <h1>Transmission Dashboard</h1>
  <div class="sub">Sign in to continue</div>
  {% if error %}<div class="err">{{ error }}</div>{% endif %}
  <form method="post">
    <input name="username" placeholder="Username" autocomplete="username" required autofocus>
    <input name="password" type="password" placeholder="Password" autocomplete="current-password" required>
    <button type="submit">Sign In</button>
  </form>
</div></body></html>
HTML

cat > "$APP_DIR/templates/dashboard.html" <<'HTML'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Transmission Dashboard</title>
<style>
*{box-sizing:border-box}
html,body{margin:0;padding:0}
body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;
     background:#0f1115;color:#e6e9ef;padding:20px;line-height:1.4}
a{color:#60a5fa;text-decoration:none}
a:hover{text-decoration:underline}

.topbar{display:flex;justify-content:space-between;align-items:center;
        margin-bottom:20px;padding-bottom:16px;border-bottom:1px solid #1e222a}
.topbar h1{margin:0;font-size:20px;font-weight:600;color:#fff}
.topbar .user-info{display:flex;align-items:center;gap:12px;font-size:13px;color:#8892a6}
.role-badge{font-size:11px;padding:2px 8px;border-radius:10px;
            background:#2a2f3a;color:#60a5fa;text-transform:uppercase;letter-spacing:.5px}

.meta{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));
      gap:12px;margin-bottom:20px}
.meta-card{background:#1a1d24;border:1px solid #262a33;padding:14px 16px;
           border-radius:10px;transition:border-color .15s}
.meta-card:hover{border-color:#3a404d}
.meta-card .label{font-size:11px;color:#8892a6;text-transform:uppercase;
                  letter-spacing:.6px;font-weight:500}
.meta-card .value{font-size:19px;font-weight:600;color:#fff;margin-top:4px}
.meta-card .sub{font-size:11px;color:#6b7280;margin-top:3px}
.mini-bar{height:5px;background:#2a2f3a;border-radius:3px;overflow:hidden;margin-top:8px}
.mini-bar>div{height:100%;border-radius:3px;transition:width .4s ease}

.add-form{display:flex;gap:8px;margin-bottom:18px}
.add-form input{flex:1;padding:11px 14px;background:#1a1d24;color:#e6e9ef;
                border:1px solid #262a33;border-radius:8px;font-size:14px}
.add-form input:focus{outline:none;border-color:#3b82f6;
                      box-shadow:0 0 0 3px rgba(59,130,246,.15)}

button{background:#2a2f3a;color:#e6e9ef;border:1px solid #363c48;
       padding:6px 10px;border-radius:6px;cursor:pointer;font-size:12px;
       font-weight:500;transition:all .15s}
button:hover{background:#363c48;border-color:#4a5260}
button:disabled{opacity:.4;cursor:not-allowed}
button.primary{background:#3b82f6;border-color:#3b82f6;color:#fff}
button.primary:hover{background:#2563eb;border-color:#2563eb}
button.danger{background:#dc2626;border-color:#dc2626;color:#fff}
button.danger:hover{background:#b91c1c}
button.warn{background:#d97706;border-color:#d97706;color:#fff}
button.warn:hover{background:#b45309}
button.ok{background:#059669;border-color:#059669;color:#fff}

.table-wrap{background:#1a1d24;border:1px solid #262a33;border-radius:10px;overflow:hidden}
table{width:100%;border-collapse:collapse}
th{background:#151820;color:#8892a6;font-weight:500;font-size:11px;
   text-transform:uppercase;letter-spacing:.6px;padding:10px 12px;
   text-align:left;border-bottom:1px solid #262a33;position:sticky;top:0;z-index:2}
td{padding:10px 12px;border-bottom:1px solid #1e222a;font-size:13px;vertical-align:middle}
tr:last-child td{border-bottom:none}
tr:hover td{background:#1e222a}
.name-cell{font-weight:500;color:#fff}
.tag{font-size:10px;background:#2a2f3a;padding:2px 6px;border-radius:4px;
     color:#8892a6;margin-top:3px;display:inline-block;font-family:monospace}
.err-text{color:#f87171;font-size:11px;margin-top:4px}

.prog-wrap{display:flex;flex-direction:column;gap:5px;min-width:160px}
.prog-row{display:flex;align-items:center;gap:7px}
.prog-label{font-size:11px;color:#8892a6;width:16px;font-weight:600}
.bar{flex:1;height:8px;background:#2a2f3a;border-radius:4px;overflow:hidden}
.bar>div{height:100%;transition:width .4s ease;border-radius:4px}
.dl-fill{background:linear-gradient(90deg,#22c55e,#4ade80)}
.ul-fill{background:linear-gradient(90deg,#3b82f6,#60a5fa)}
.prog-val{font-size:11px;color:#b0b8c4;width:40px;text-align:right;font-variant-numeric:tabular-nums}

.speed-cell{font-size:12px;font-variant-numeric:tabular-nums;white-space:nowrap}
.speed-dl{color:#4ade80}
.speed-ul{color:#60a5fa}
.speed-sep{color:#4a5260;margin:0 4px}

.gofile-cell{text-align:center}
.gofile-empty{color:#4a5260;font-size:12px}

/* ─── FIX #2: clickable full GoFile URL ─── */
.gofile-link{display:inline-block;color:#60a5fa;font-size:11px;
             word-break:break-all;overflow-wrap:anywhere;
             max-width:100%;line-height:1.35;padding:2px 4px;
             border-radius:4px;transition:background .15s}
.gofile-link:hover{text-decoration:underline;background:rgba(96,165,250,.08)}

.status{padding:3px 8px;border-radius:5px;font-size:11px;font-weight:500;
        white-space:nowrap;display:inline-block}
.st-downloading{background:rgba(59,130,246,.2);color:#93c5fd}
.st-seeding{background:rgba(34,197,94,.2);color:#86efac}
.st-paused,.st-stopped{background:rgba(107,114,128,.2);color:#9ca3af}
.st-completed{background:rgba(34,197,94,.2);color:#86efac}
.st-uploading{background:rgba(8,145,178,.25);color:#67e8f9}
.st-uploaded{background:rgba(5,150,105,.25);color:#6ee7b7}
.st-upload_failed{background:rgba(220,38,38,.25);color:#fca5a5}
.st-cancelled,.st-file_deleted,.st-torrent_removed{background:rgba(127,29,29,.4);color:#fca5a5}
.st-unknown,.st-checking,.st-queued{background:rgba(217,119,6,.25);color:#fcd34d}
.st-not_added,.st-not_found{background:rgba(55,65,81,.4);color:#9ca3af}

.actions{display:flex;flex-wrap:wrap;gap:5px}

.modal-backdrop{display:none;position:fixed;inset:0;background:rgba(0,0,0,.85);
                backdrop-filter:blur(4px);align-items:center;justify-content:center;
                z-index:100;padding:20px}
.modal-backdrop.open{display:flex}
.modal{background:#1a1d24;border:1px solid #262a33;border-radius:12px;
       padding:18px;width:min(960px,100%);max-height:92vh;display:flex;
       flex-direction:column;gap:12px;box-shadow:0 20px 60px rgba(0,0,0,.6)}
.modal-head{display:flex;justify-content:space-between;align-items:center}
.modal-title{font-weight:600;font-size:15px;color:#fff}
.modal video{width:100%;max-height:65vh;background:#000;border-radius:8px;outline:none}
.modal-footer{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.mode-tabs{display:flex;gap:6px}
.mode-tab{padding:6px 12px;border-radius:6px;background:#2a2f3a;color:#e6e9ef;
          border:1px solid #363c48;cursor:pointer;font-size:12px}
.mode-tab.active{background:#3b82f6;border-color:#3b82f6;color:#fff}
.hint{color:#8892a6;font-size:12px}
.warn-box{background:rgba(217,119,6,.15);border:1px solid rgba(217,119,6,.4);
          color:#fcd34d;padding:8px 12px;border-radius:6px;font-size:12px;margin-top:6px}

.modal pre{background:#0a0c10;color:#c0c8d4;padding:14px;border-radius:8px;
           overflow:auto;font-size:11px;line-height:1.5;max-height:65vh;
           font-family:"SF Mono",Monaco,Consolas,monospace;white-space:pre-wrap;
           border:1px solid #262a33}
.log-controls{display:flex;gap:8px;align-items:center;margin-bottom:4px;flex-wrap:wrap}
.log-controls select{padding:6px 10px;background:#0f1115;color:#e6e9ef;
                     border:1px solid #2a2f3a;border-radius:6px;font-size:12px}

.pagination{display:flex;gap:10px;align-items:center;justify-content:center;
            margin-top:16px;font-size:13px;color:#8892a6}
.pagination button{padding:7px 14px}

.empty{text-align:center;padding:40px 20px;color:#6b7280}
.empty .icon{font-size:32px;margin-bottom:8px;opacity:.5}

@media(max-width:768px){
  body{padding:12px}
  .meta{grid-template-columns:repeat(auto-fit,minmax(140px,1fr))}
  th,td{padding:8px}
  .meta-card{padding:10px 12px}
}
</style></head><body>

<div class="topbar">
  <h1>Transmission Dashboard</h1>
  <div class="user-info">
    <span>{{ current_user }}</span>
    <span class="role-badge">{{ current_role }}</span>
    {% if is_admin %}
      <button onclick="openLogs()">📋 Logs</button>
    {% endif %}
    <a href="/logout">Logout</a>
  </div>
</div>

<div class="meta" id="meta"></div>

<!-- ─── FIX #1: add form now visible to ALL logged-in users ─── -->
<form class="add-form" onsubmit="addTorrent(event)">
  <input id="addUrl" placeholder="Magnet link or .torrent URL" autocomplete="off">
  <button type="submit" class="primary">Add Torrent</button>
</form>

<div class="table-wrap">
<table>
<thead><tr>
  <th style="width:22%">Name</th>
  <th style="width:9%">Status</th>
  <th style="width:15%">Progress</th>
  <th style="width:6%">Size</th>
  <th style="width:12%">Speed</th>
  <th style="width:14%">GoFile</th>
  <th style="width:22%">Actions</th>
</tr></thead>
<tbody id="list"></tbody>
</table>
</div>

<div class="pagination" id="pagination"></div>

<!-- Video modal (admin only — button hidden for non-admin) -->
<div class="modal-backdrop" id="videoModal">
  <div class="modal">
    <div class="modal-head">
      <div class="modal-title" id="videoTitle"></div>
      <button onclick="closeVideo()">✕ Close</button>
    </div>
    <video id="videoPlayer" controls preload="metadata"></video>
    <div id="videoWarn"></div>
    <div class="modal-footer">
      <div class="mode-tabs" id="modeTabs">
        <button class="mode-tab active" onclick="switchMode('optimized')">Optimised</button>
        <button class="mode-tab" onclick="switchMode('basic')">Basic</button>
        <button class="mode-tab" onclick="switchMode('mp4')">Force MP4</button>
      </div>
      <span class="hint" id="modeHint"></span>
      <a id="downloadLink" href="#" style="margin-left:auto">⬇ Download</a>
    </div>
  </div>
</div>

<!-- Logs modal (admin only) -->
<div class="modal-backdrop" id="logsModal">
  <div class="modal">
    <div class="modal-head">
      <div class="modal-title">Application logs (last 7 days)</div>
      <button onclick="closeLogs()">✕ Close</button>
    </div>
    <div class="log-controls">
      <select id="logLevel" onchange="refreshLogs()">
        <option value="">All levels</option>
        <option value="INFO">INFO</option>
        <option value="WARNING">WARNING</option>
        <option value="ERROR">ERROR</option>
      </select>
      <button onclick="refreshLogs()">↻ Refresh</button>
      <span class="hint">Showing up to 500 newest lines</span>
    </div>
    <pre id="logContent">Loading…</pre>
  </div>
</div>

<script>
const IS_ADMIN = {{ 'true' if is_admin else 'false' }};
const STATUS_LABEL = {
  "paused":"Paused","downloading":"Downloading","seeding":"Seeding",
  "checking":"Checking","queued":"Queued","completed":"Completed",
  "uploading":"Uploading to GoFile","uploaded":"Uploaded",
  "upload_failed":"Upload failed","cancelled":"Cancelled",
  "file_deleted":"File deleted","torrent_removed":"Removed",
  "not_added":"Not added","not_found":"Not found","unknown":"Unknown",
};

function fmtBytes(n){ if(!n) return "0 B"; const u=["B","KB","MB","GB","TB","PB"]; let i=0;
  while(n>=1024&&i<u.length-1){n/=1024;i++;} return n.toFixed(2)+" "+u[i]; }
function fmtSpeed(n){ if(!n) return "0 B/s"; return fmtBytes(n)+"/s"; }
function esc(s){ return String(s).replace(/[&<>"']/g,c=>({
  "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c])); }

function computeStatus(t){
  if(t.upload_status === "completed") return "uploaded";
  if(t.upload_status === "uploading") return "uploading";
  if(t.upload_status === "failed")    return "upload_failed";
  if(t.upload_status === "cancelled") return "cancelled";
  if(t.file_deleted && t.torrent_removed) return "cancelled";
  if(t.file_deleted) return "file_deleted";
  if(t.torrent_removed) return "completed";
  if(t.download_progress >= 100) return "completed";
  return (t.download_status || "unknown");
}

async function refreshMeta(){
  try{
    const m = await fetch("/api/metadata").then(r=>r.json());
    const d=m.disk||{}, r=m.ram||{};
    // ─── FIX #3: labels say "system-wide" for up/down ───
    // ─── FIX #6: new Total BW card next to down/up/RAM ───
    document.getElementById("meta").innerHTML = `
      <div class="meta-card"><div class="label">Disk</div>
        <div class="value">${d.used_gb||0} / ${d.total_gb||0} GB</div>
        <div class="sub">${d.percent||0}% used</div>
        <div class="mini-bar"><div style="width:${d.percent||0}%;background:#4ade80"></div></div></div>
      <div class="meta-card"><div class="label">Downloads dir</div>
        <div class="value">${m.downloads_gb||0} / ${m.max_dir_gb||50} GB</div>
        <div class="sub">${m.active||0} active · cap ${m.max_dir_gb||50}GB</div>
        <div class="mini-bar"><div style="width:${Math.min(100,(m.downloads_gb||0)/(m.max_dir_gb||50)*100)}%;background:#3b82f6"></div></div></div>
      <div class="meta-card"><div class="label">Download</div>
        <div class="value" style="color:#4ade80">${fmtSpeed(m.download_speed)}</div>
        <div class="sub">system-wide</div></div>
      <div class="meta-card"><div class="label">Upload</div>
        <div class="value" style="color:#60a5fa">${fmtSpeed(m.upload_speed)}</div>
        <div class="sub">system-wide</div></div>
      <div class="meta-card"><div class="label">RAM</div>
        <div class="value">${r.used_gb||0} / ${r.total_gb||0} GB</div>
        <div class="sub">${r.percent||0}% used</div>
        <div class="mini-bar"><div style="width:${r.percent||0}%;background:#a78bfa"></div></div></div>
      <div class="meta-card"><div class="label">Total BW</div>
        <div class="value" style="color:#fbbf24">${fmtBytes(m.total_bandwidth_bytes||0)}</div>
        <div class="sub">↑+↓ since boot</div></div>`;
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
      const dlSpeed = t.download_rate || 0;
      const ulSpeed = t.effective_upload_rate || 0;

      // ─── FIX #2: full clickable GoFile URL (not button) ───
      const gofileCell = t.gofile_url
        ? `<a class="gofile-link" href="${esc(t.gofile_url)}" target="_blank"
              rel="noopener" title="${esc(t.gofile_url)}">${esc(t.gofile_url)}</a>`
        : `<span class="gofile-empty">—</span>`;

      // ─── FIX #1: play button admin-only; download stays for all ───
      let actions = "";
      if(t.has_local_file){
        if(IS_ADMIN){
          actions += `<button class="primary" onclick="play(${t.id},'${esc(name).replace(/'/g,"\\'")}','${esc(t.file_path||'').split('.').pop()}')">▶ Play</button>`;
        }
        actions += `<a href="/download/${t.id}" style="display:inline-block;background:#2a2f3a;color:#e6e9ef;border:1px solid #363c48;padding:6px 10px;border-radius:6px;font-size:12px;text-decoration:none">⬇</a>`;
      }
      actions += `<button onclick="act('resubmit',${t.id})" title="Reuse file if present, else re-download">↻ Resubmit</button>`;
      if(status !== "cancelled" && status !== "file_deleted"){
        actions += `<button class="danger" onclick="cancel(${t.id})" title="Remove torrent and file">✕ Cancel</button>`;
      }
      if(IS_ADMIN){
        if(t.can_pause) actions += `<button onclick="act('pause',${t.id})" title="Pause">⏸</button>`;
        if(t.can_resume) actions += `<button onclick="act('resume',${t.id})" title="Resume">▶</button>`;
        if(t.has_local_file && !t.file_deleted){
          actions += `<button class="warn" onclick="del('delete-file',${t.id})" title="Delete file only">🗑 File</button>`;
        }
        actions += `<button class="danger" onclick="del('delete-entry',${t.id})" title="Delete DB entry">🗑 Entry</button>`;
      }

      return `<tr>
        <td>
          <div class="name-cell">${esc(name)}</div>
          ${t.unique_key?`<span class="tag">${esc(t.unique_key)}</span>`:""}
          ${t.upload_error?`<div class="err-text">${esc(t.upload_error)}</div>`:""}
        </td>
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
        <td class="speed-cell">
          <span class="speed-dl">↓ ${fmtSpeed(dlSpeed)}</span>
          <span class="speed-sep">·</span>
          <span class="speed-ul">↑ ${fmtSpeed(ulSpeed)}</span>
        </td>
        <td class="gofile-cell">${gofileCell}</td>
        <td><div class="actions">${actions}</div></td>
      </tr>`;
    }).join("");
    document.getElementById("list").innerHTML = rows ||
      '<tr><td colspan="7"><div class="empty"><div class="icon">📭</div>No torrents yet</div></td></tr>';
    renderPagination();
  }catch(e){ console.error(e); }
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
    "delete-file": "Delete the file from disk? Torrent will be paused.",
    "delete-entry": "Delete DB entry? Also removes torrent and (if last reference) the file.",
  };
  if(!confirm(msgs[action]||"Delete?")) return;
  const r = await fetch(`/api/items/${id}/${action}`, {method:"DELETE"}).then(r=>r.json());
  if(r.error) alert(r.error);
  refreshItems(); refreshMeta();
}

async function cancel(id){
  if(!confirm("Cancel this torrent and delete its file?")) return;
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

/* ---------- Video player (admin only) ---------- */
let currentVideo = {id: null, ext: null, mode: "optimized"};

function play(id, name, ext){
  if(!IS_ADMIN) return;
  currentVideo = {id, ext: (ext||"").toLowerCase(), mode: "optimized"};
  document.getElementById("videoTitle").textContent = name||"";
  document.getElementById("downloadLink").href = `/download/${id}`;
  loadVideo();
  document.getElementById("videoModal").classList.add("open");
}
function switchMode(mode){
  currentVideo.mode = mode;
  document.querySelectorAll(".mode-tab").forEach(b => b.classList.remove("active"));
  const idx = {optimized:0, basic:1, mp4:2}[mode];
  document.querySelectorAll(".mode-tab")[idx].classList.add("active");
  loadVideo();
}
function loadVideo(){
  const v = document.getElementById("videoPlayer");
  const {id, ext, mode} = currentVideo;
  let url = `/stream/${id}`;
  const hint = document.getElementById("modeHint");
  const warn = document.getElementById("videoWarn");
  v.pause(); v.removeAttribute("src"); v.load();
  warn.innerHTML = "";
  if(mode === "basic"){ url += "?mode=basic"; hint.textContent = "Flask send_file (universal fallback)"; }
  else if(mode === "mp4"){ url += "?mime=video/mp4"; hint.textContent = "Forced MP4 MIME (try for MKV on Chrome/Firefox)"; }
  else { hint.textContent = "Range-based chunked stream (best for seeking)"; }
  v.src = url; v.load();
  v.play().catch(()=>{});
  const test = document.createElement('video');
  if(ext === "mkv"){
    const can = test.canPlayType('video/x-matroska');
    const canMp4 = test.canPlayType('video/mp4');
    if(!can && mode !== "mp4"){
      warn.innerHTML = `<div class="warn-box">Your browser may not play MKV directly. Try <b>Force MP4</b> — if that fails, download and use VLC.</div>`;
    } else if(!can && !canMp4){
      warn.innerHTML = `<div class="warn-box">This browser cannot play MKV or MP4. Please download and use VLC.</div>`;
    }
  } else if(ext && !test.canPlayType(`video/${ext}`)){
    warn.innerHTML = `<div class="warn-box">Container <b>.${ext}</b> may not be supported. Try <b>Basic</b> or download and use VLC.</div>`;
  }
}
function closeVideo(){
  const v = document.getElementById("videoPlayer");
  v.pause(); v.removeAttribute("src"); v.load();
  document.getElementById("videoModal").classList.remove("open");
}

/* ---------- Logs (admin only) ---------- */
async function refreshLogs(){
  const level = document.getElementById("logLevel").value;
  const el = document.getElementById("logContent");
  el.textContent = "Loading…";
  try{
    const r = await fetch(`/api/logs?lines=500&level=${level}`).then(r=>r.json());
    el.textContent = (r.logs||[]).join("\n") || "(no logs yet)";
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
echo "Dashboard running on http://127.0.0.1:5000 (localhost only)"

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
# [8/8] Cloudflare tunnel + firewall
# ------------------------------------------------------------
echo "=== [8/8] Cloudflare tunnel + firewall ==="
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
    ufw deny 9091/tcp >/dev/null 2>&1 || true
    ufw deny 5000/tcp >/dev/null 2>&1 || true
    ufw deny 51413/tcp >/dev/null 2>&1 || true
    ufw deny 51413/udp >/dev/null 2>&1 || true
fi

echo
echo "============================================================"
echo " Setup complete"
echo "============================================================"
echo " OS:             ${PRETTY_NAME:-unknown}"
echo " Target user:    $TARGET_USER"
echo " Download dir:   $DOWNLOAD_DIR"
echo " Limits:         dir=${MAX_DOWNLOAD_SIZE_GB}GB · per-torrent=${MAX_TORRENT_SIZE_GB}GB · queue=${MAX_QUEUE_SIZE}"
echo " Transmission:   http://127.0.0.1:9091  (localhost only, whitelisted)"
echo " Dashboard:      http://127.0.0.1:5000  (localhost only)"
[[ -n "$PUBLIC_URL" ]] && echo " Public URL:     $PUBLIC_URL" \
                       || echo " Public URL:     (check /tmp/cloudflared.log)"
echo
echo " Logins:         admin / admin123   |   user / user123"
echo " Logs:           $LOG_DIR  (7-day retention)"
echo
echo " Firewall: 9091 / 5000 / 51413 denied from public."
echo " Only the Cloudflare tunnel reaches the dashboard."
echo "============================================================"
