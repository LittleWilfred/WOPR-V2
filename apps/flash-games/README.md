# Flash games, chess, and Pi Paddle

This folder is the WOPR game library served on port 8097.

- `server.py` — Python 3 standard library HTTP server
- `index.html` — library page
- `play.html` — Ruffle player page
- `chess/` — HTML5 chess (computer, two players on one device, or LAN two-player)
- `pi-paddle.swf` — built-in Flash game, released as CC0-1.0

Ruffle is **not** stored in this repository. `scripts/install-flash-games.sh` downloads the official self-hosted web release at install time, or unpacks a local zip when `RUFFLE_ZIP` is set.

No commercial or copyrighted games are included. Add only `.swf` files you own or that are free to share.
