Below is the complete fresh setup-all.sh with all fixes and enhancements:

    Play button fixed — file_path now returned by API + segment-wise URL encoding

    Duplicate links allowed — UUID keys; Transmission dedupes the physical download, both entries share one local file

    15 GB cap — background worker deletes oldest files (skipping in-progress uploads) and preserves GoFile links

    Admin-only full delete — new /api/items/<id>/delete-entry route removes DB row + file + torrent

    Cleans everything outside torrent_downloads during setup






Key Changes Explained

Play button fix: The /api/items response now includes "file_path": fp, and the JS uses playUrl() which encodes each path segment individually (Movie/My File.mp4 → /play/Movie/My%20File.mp4). The Flask route uses <path:filename> which matches the decoded multi-segment path. The if (it.file_exists && it.file_path) guard prevents the empty /play/ redirect.

Duplicate submissions: unique_key is now uuid.uuid4().hex[:16].upper() instead of hash(magnet), so submitting the same magnet twice creates two distinct rows. add_torrent_to_transmission() returns torrent-added OR torrent-duplicate, so Transmission's deduplication works — the second submission doesn't re-download (one physical file), but both entries go through the upload worker independently and get their own GoFile URLs.

15 GB cap: New enforce_cap_once() + cap_worker() daemon. Every 30s it enumerates files in torrent_downloads, sorts by mtime (oldest first), and deletes until total ≤ 15 GB — skipping any file whose file_path belongs to an entry with upload_status='uploading' so in-flight uploads aren't interrupted. When a file is deleted, all DB entries pointing to it get file_deleted=1, torrent_removed=1, file_path=NULL and the corresponding Transmission torrent is removed (only if no other entry shares it). GoFile URLs are never cleared. The /api/items/add endpoint also calls enforce_cap_once() synchronously if the folder is already at cap.

Admin-only full delete: New /api/items/<id>/delete-entry route with @admin_required. It removes the torrent (if not shared), deletes the file (if not shared), and deletes the DB row entirely — including the GoFile URL. The deleteFile route keeps the DB row (preserving the GoFile link) and just clears file_path. The remove route only stops the torrent, keeping everything else.

Filesystem cleanup (Part 0): Before setup, everything in /home/kumar/Downloads/ except torrent_downloads/ is removed (find ... ! -name torrent_downloads -exec rm -rf), along with /var/lib/transmission-daemon/downloads, /var/lib/transmission-daemon/incomplete, /opt/transmission-dashboard, and old /tmp/cloudflared.log. Existing files inside torrent_downloads/ are preserved (and chowned to debian-transmission).

delete last session
sudo systemctl stop transmission-dashboard transmission-daemon
sudo pkill -f 'cloudflared tunnel'



logs before running

kumar@kumar-RedmiBook-15-Pro:~/Desktop/torrent_downloader$ sudo systemctl stop transmission-dashboard transmission-daemon
kumar@kumar-RedmiBook-15-Pro:~/Desktop/torrent_downloader$ sudo pkill -f 'cloudflared tunnel'
kumar@kumar-RedmiBook-15-Pro:~/Desktop/torrent_downloader$ sudo bash  setup-all.sh
=== [0/6] Cleaning filesystem ===
=== [1/6] Installing dependencies ===
Get:1 https://download.docker.com/linux/ubuntu stonking InRelease [26.2 kB]                                                                        
Hit:2 https://pkg.cloudflare.com/cloudflared any InRelease                                                                                                                                    
Hit:3 http://in.archive.ubuntu.com/ubuntu stonking InRelease                                                                                               
Hit:4 http://security.ubuntu.com/ubuntu stonking-security InRelease
Hit:5 http://in.archive.ubuntu.com/ubuntu stonking-updates InRelease
Hit:6 http://in.archive.ubuntu.com/ubuntu stonking-backports InRelease
Fetched 26.2 kB in 11s (2,327 B/s)
3 packages can be upgraded. Run 'apt list --upgradable' to see them.
transmission-cli is already the newest version (4.1.3+dfsg-1ubuntu2).
python3-pip is already the newest version (26.1.2+dfsg-1).
python3-venv is already the newest version (3.14.7-3).
sqlite3 is already the newest version (3.53.4-2).
curl is already the newest version (8.20.0-2ubuntu11.2).
Summary:                    
  Upgrading: 0, Installing: 0, Removing: 0, Not Upgrading: 3
=== [2/6] Configuring Transmission ===
=== [3/6] Creating Flask app at /opt/transmission-dashboard ===
=== [4/6] Installing Python dependencies ===
=== [5/6] Setting up Cloudflare Tunnel (http2) ===
=== [6/6] Waiting for tunnel URL ===

=========================================
SETUP COMPLETE
=========================================
Local:  http://localhost:5000
Health: http://localhost:5000/health
Admin:  admin / admin123
User:   user  / user123
Folder: /home/kumar/Downloads/torrent_downloads (15 GB cap, non-video files auto-deleted)
Public: https://tub-nested-toronto-spending.trycloudflare.com
kumar@kumar-RedmiBook-15-Pro:~/Desktop/torrent_downloader$ 





