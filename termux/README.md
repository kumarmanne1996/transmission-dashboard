The Self-Contained Termux Script

Save the following code as setup-termux.sh in your Termux home directory (e.g., ~/setup-termux.sh), then run it with bash setup-termux.sh.


🔧 How to Use It

    Save the script as setup-termux.sh in Termux (~/setup-termux.sh).

    Run it with bash setup-termux.sh. The script will prompt you for all configuration values.

    Wait for the setup to finish. Near the end, it will print the public trycloudflare.com URL.

    Open that URL in any browser to access your dashboard remotely.

⚠️ Important Notes

    Temporary URL: The Quick Tunnel URL is temporary and changes each time you start a new tunnel. It stops working when the cloudflared process exits.

    Persistence: The tunnel and the Flask app are started with nohup, but they will terminate if Termux is closed. For 24/7 operation, consider using termux-services or termux-boot to keep them alive.

    Default Credentials: The embedded app uses admin/admin123 and user/user123. You can change these by setting the ADMIN_PASS and USER_PASS environment variables before starting the dashboard, or by editing the app.py file after deployment.

    Templates: The original repository's templates were not retrievable, so minimal functional templates are embedded. They provide login and a basic torrent list with pause/resume actions.

This script provides a complete, self-contained deployment of the Transmission dashboard on Termux with a Cloudflare Quick Tunnel, requiring no external code downloads during setup.
