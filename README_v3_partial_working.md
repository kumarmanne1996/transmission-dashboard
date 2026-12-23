What This Script Does

Transmission setup (Part 1): Includes all permission fixes from the previous conversation—home directory traversal (chmod 755), recursive ownership and permissions on ~/Downloads, stale .resume file cleanup, umask = 0, and AppArmor override.

Flask app (Part 2): Creates a complete application at /opt/transmission-dashboard with:

    /health — Returns Hyderabad weather via Open-Meteo (no API key)

    /login — Basic session auth (admin/admin123 by default)

    /dashboard — Single-page dashboard with add torrent, progress table, file list, play/delete buttons

    /api/torrents — Merges Transmission RPC data with SQLite entries

    /api/torrents/add — Checks 30GB folder limit before adding

    /api/torrents/resubmit — Re-adds magnet links

    /api/files — Lists ~/Downloads with total size

    /api/files/delete — Deletes a file (with path traversal protection)

    /play/<filename> — Renders video page

    /stream/<filename> — Streams video with conditional=True for Range support 

Cloudflare Tunnel (Part 3): Uses cloudflared tunnel --url http://localhost:5000 --protocol http2 to create a free quick tunnel . The http2 protocol is explicitly set as requested.
Post-Setup Notes

    Change default credentials: Edit /etc/systemd/system/transmission-dashboard.service and change DASH_USER/DASH_PASS, then systemctl daemon-reload && systemctl restart transmission-dashboard.

    Tunnel URL: Printed at the end and logged to /tmp/cloudflared.log. Quick tunnels are ephemeral—the URL changes on restart.

    Stop commands:
    bash

    sudo systemctl stop transmission-dashboard transmission-daemon
    pkill -f 'cloudflared tunnel'
    
    
    
    
logs after run
sudo bash setup-all.sh
[sudo: authenticate] Password: 
sudo: Authentication failed, try again.
[sudo: authenticate] Password: 
=== [1/6] Installing dependencies ===
Hit:1 https://download.docker.com/linux/ubuntu stonking InRelease                                                                                  
Hit:2 https://pkg.cloudflare.com/cloudflared any InRelease                                                                                                   
Hit:3 http://security.ubuntu.com/ubuntu stonking-security InRelease                                                                                          
Hit:4 http://in.archive.ubuntu.com/ubuntu stonking InRelease
Hit:5 http://in.archive.ubuntu.com/ubuntu stonking-updates InRelease
Hit:6 http://in.archive.ubuntu.com/ubuntu stonking-backports InRelease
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
Folder: /home/kumar/Downloads/torrent_downloads
Public: https://collapse-org-vessel-making.trycloudflare.com

Auto-delete after upload is OFF by default.
Enable: edit /etc/systemd/system/transmission-dashboard.service,
        set DELETE_AFTER_UPLOAD=true, then: systemctl daemon-reload && systemctl restart transmission-dashboard

