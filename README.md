# WOPR V2

**War Operation Plan Response Version 2** — offline intelligence for a Raspberry Pi 5.

WOPR V2 turns a Pi into a local network server for maps, a reference library, optional AI chat, media, downloads, games, and a dashboard. After install, phones and computers on the same LAN can use the apps in a browser. Several services keep working with no internet.

This repository contains the installers and the custom web apps. Third-party programs (Kiwix, Ollama, Open WebUI, Jellyfin, qBittorrent, Ruffle, MapLibre, and others) are downloaded at install time and keep their own licenses.

## Hardware and OS

- Raspberry Pi 5
- 64-bit Raspberry Pi OS, Debian Bookworm or Trixie
- A large microSD card, USB SSD, or NVMe drive (see storage tips below)
- Internet access during install, to download packages, map tiles, ZIM files, and models
- `sudo` access

The custom dashboard, maps, and games servers use Python 3 from Raspberry Pi OS. No extra Python packages are required for those apps.

## Port map

| Port | Service | What it is |
| --- | --- | --- |
| 8088 | Dashboard | Home page with links, status dots, wallpapers, and display-only troubleshooting text |
| 8080 | Kiwix | Offline ZIM library |
| 8081 | Offline maps | Utah-region example map with address search and terrain |
| 8082 | qBittorrent | Headless `qbittorrent-nox` web UI |
| 3000 | Open WebUI | Browser chat in front of Ollama |
| 11434 | Ollama | Local model API |
| 8096 | Jellyfin | Movies and photos |
| 8097 | Flash games and chess | Ruffle player, Pi Paddle, and LAN chess |

Samba, when installed with Jellyfin, uses the usual Windows file-sharing ports.

## Quick start

Clone the repository onto the Pi:

```bash
git clone https://github.com/LittleWilfred/WOPR-V2.git
cd WOPR-V2
```

Install everything:

```bash
bash setup-wopr.sh --all
```

Interactive menu (default when you run the script with a terminal and no flags):

```bash
bash setup-wopr.sh
```

Install or skip selected components:

```bash
bash setup-wopr.sh --only kiwix,maps,dashboard
bash setup-wopr.sh --skip jellyfin,qbittorrent --non-interactive
bash setup-wopr.sh --help
```

Each component can also be installed on its own:

```bash
bash scripts/install-kiwix.sh
bash scripts/install-ai-chat.sh
bash scripts/install-offline-maps.sh
bash scripts/install-jellyfin.sh
bash scripts/install-flash-games.sh
bash scripts/install-qbittorrent.sh
bash scripts/install-dashboard.sh
```

Installers are safe to run again. They update app files and keep saved dashboard settings, wallpapers, Jellyfin media, Flash `.swf` files, qBittorrent passwords, and the Open WebUI secret.

After install, open the dashboard at `http://<pi-ip>:8088`. The other apps are linked from that page. Replace `<pi-ip>` with the address printed by `hostname -I`.

## What each component does

### Dashboard (8088)

A LAN home page. Links are built from the address you used to open the dashboard plus each app port, so the same page works from any device. Troubleshooting text is display-only; the dashboard never runs commands.

### Kiwix (8080)

Serves a small offline library: dictionary, Ready.gov, post-disaster notes, water/food/knots, medical guides, Appropedia, Energypedia, and two Stack Exchange sites. About 5.7 GB.

### AI chat (3000 / 11434)

Installs Ollama, pulls `llama3.2:1b`, and runs Open WebUI in Docker. The first visit to Open WebUI asks you to create a local account. The generated secret is stored in `~/wopr-ai/open-webui-secret`.

### Offline maps (8081)

Default coverage is Utah and nearby parts of Idaho, Wyoming, Colorado, and Nevada. Search works offline for addresses, towns, landmarks, roads, trails, water, and latitude/longitude. Terrain views add hillshade and contour lines.

To use another region, set the variables in [apps/maps/README.md](apps/maps/README.md) before running the maps installer.

### Jellyfin (8096)

Installs Jellyfin from the official apt repository, creates `/srv/jellyfin/movies` and `/srv/jellyfin/photos`, and optionally shares `/srv/jellyfin` over Samba. Set `JELLYFIN_SAMBA=0` to skip the share. The share user is the invoking login user (`${SUDO_USER:-$USER}`), not a hardcoded name.

### Flash games and chess (8097)

Serves a small game library. Ruffle is downloaded from the official self-hosted release at install time. For an offline install, download `ruffle-0.8.0-web-selfhosted.zip` yourself and run:

```bash
RUFFLE_ZIP=/path/to/ruffle-0.8.0-web-selfhosted.zip bash scripts/install-flash-games.sh
```

Pi Paddle and Chess were written for this project and released as CC0. No commercial games are included. Add only `.swf` files you own or that are free to share.

### qBittorrent (8082)

Installs `qbittorrent-nox` with `--confirm-legal-notice`. On first install it sets a web password and stores it in `/root/qbittorrent-login.txt` (root only). Re-running the installer leaves an existing password alone. Use qBittorrent only for content you have the right to download.

## Storage and NVMe tips

- A full install needs tens of gigabytes: Kiwix ~6 GB, maps ~2–4 GB, Ollama and Open WebUI several more, plus whatever media and downloads you add.
- Prefer USB SSD or NVMe over a small SD card. Put large folders on the bigger disk:
  - Kiwix: `KIWIX_DIR=/mnt/data/kiwix`
  - Maps: `MAP_INSTALL_DIR=/mnt/data/offline-map`
  - AI files: `WOPR_AI_DIR=/mnt/data/wopr-ai`
- Jellyfin media lives in `/srv/jellyfin`. You can bind-mount a disk there.
- Check free space with `df -h /` before a full install.

## Troubleshooting

Show the Pi address and listening ports:

```bash
hostname -I
sudo ss -ltnp
```

Service status:

```bash
sudo systemctl status pi-dashboard --no-pager
sudo systemctl status kiwix --no-pager
sudo systemctl status offline-map --no-pager
sudo systemctl status qbittorrent --no-pager
sudo systemctl status jellyfin --no-pager
sudo systemctl status flash-games --no-pager
sudo systemctl status ollama --no-pager
sudo docker ps -a --filter name=open-webui
```

Logs:

```bash
sudo journalctl -u pi-dashboard -n 50 --no-pager
sudo journalctl -u offline-map -n 50 --no-pager
sudo docker logs --tail 50 open-webui
```

If a port is already taken, each installer stops or warns instead of killing the other program. Override ports with the variables documented in `--help` output and in the component scripts (`PI_DASHBOARD_PORT`, `FLASH_GAMES_PORT`, `QBT_WEBUI_PORT`, and so on).

Open Jellyfin and the other apps with `http://`, not `https://`.

## Repository layout

```
setup-wopr.sh              Master installer
scripts/                   One installer per component
scripts/lib/common.sh      Shared checks and helpers
apps/dashboard/            Dashboard server and UI
apps/maps/                 Map viewer, search server, and index builder
apps/flash-games/          Game library, chess, and Pi Paddle
```

## License

The WOPR V2 installers and custom apps in this repository are released under the [MIT License](LICENSE).

Pi Paddle and Chess are additionally marked CC0-1.0 in their source comments.

None of the files committed here are GPL-licensed copies of upstream programs. Software installed at runtime keeps its own license, including:

| Software | Typical license | Notes |
| --- | --- | --- |
| Kiwix tools and ZIM files | GPL and content-specific licenses | Downloaded from download.kiwix.org |
| Ollama | MIT | Installed from ollama.com |
| Open WebUI | BSD-style / Open WebUI license | Docker image `ghcr.io/open-webui/open-webui` |
| Jellyfin | GPL-2.0 | Installed from repo.jellyfin.org |
| qBittorrent | GPL-2.0-or-later | Installed from Debian packages |
| Ruffle | MIT or Apache-2.0 | Official self-hosted web release, downloaded at install |
| MapLibre GL JS | BSD-3-Clause | Downloaded at maps install |
| PMTiles / Protomaps | BSD-3-Clause and basemap terms | Tiles and viewer files downloaded at maps install |
| OpenStreetMap data | ODbL | Shown with attribution on the map |
| Mapterhorn elevation | See Mapterhorn attribution | Terrain tiles downloaded at maps install |
| OpenAddresses | Source-specific open data licenses | Address extracts downloaded at maps install |
| Samba | GPL-3.0 | Optional, installed with Jellyfin |
| Docker | Apache-2.0 | Installed if AI chat is selected |

Read each upstream license before redistributing those programs or their data.
