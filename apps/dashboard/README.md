# WOPR dashboard

Customizable LAN home page on port 8088. Python 3 standard library only.

- `server.py` — dashboard server (never runs shell commands)
- `index.html` — UI, including wallpaper customization
- `defaults.json` — default links and display-only troubleshooting text for every WOPR service

Saved settings live in `/var/lib/pi-dashboard` and are kept when the installer is run again.
