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
