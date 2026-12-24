#!/usr/bin/env bash
# Offline map server for a Raspberry Pi 5, with search and terrain.
# Default region: Utah and nearby parts of Idaho, Wyoming, Colorado, and Nevada.
# The map stays on port 8081 (service offline-map).
#
# Region overrides (see apps/maps/README.md):
#   MAP_BBOX MAP_TERRAIN_BBOX MAP_OA_SOURCES MAP_CENTER MAP_ZOOM MAP_TITLE MAP_BASEMAP
#
# Safe to run again. Existing tiles, viewer files, terrain, and search index are reused.
#
# Run: bash scripts/install-offline-maps.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_SRC="$REPO_ROOT/apps/maps"

wopr_init_priv
wopr_require_pi
LOGIN_USER="$(wopr_login_user)"
[[ -n "$LOGIN_USER" ]] || die "Could not determine the login user. Set WOPR_USER."

INSTALL_DIR="${MAP_INSTALL_DIR:-$(eval echo "~${LOGIN_USER}")/offline-map}"
PORT="${MAP_PORT:-8081}"
PMTILES_VERSION="1.31.2"
MAPLIBRE_VERSION="5.6.1"
PMTILES_JS_VERSION="4.3.0"
BASEMAPS_VERSION="5.7.2"
CONTOUR_VERSION="0.2.0"
MAP_BBOX="${MAP_BBOX:--117.0,36.8,-107.0,43.8}"
MAP_TERRAIN_BBOX="${MAP_TERRAIN_BBOX:--117.8,36.2,-106.2,44.4}"
TERRAIN_MAXZOOM=10
MAPTERHORN="https://download.mapterhorn.com/planet.pmtiles"
OA_API="https://batch.openaddresses.io/api"
MAP_OA_SOURCES="${MAP_OA_SOURCES:-us/ut/statewide us/id/statewide us/wy/statewide us/co/statewide us/nv/elko us/nv/white_pine us/nv/lincoln us/nv/eureka us/nv/nye us/nv/lander us/nv/clark}"
MAP_CENTER="${MAP_CENTER:--111.89,40.76}"
MAP_ZOOM="${MAP_ZOOM:-7}"
MAP_TITLE="${MAP_TITLE:-Utah region offline map}"
MAP_BASEMAP="${MAP_BASEMAP:-utah-region.pmtiles}"

if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
  echo "Installing download tools..."
  $SUDO apt-get update
  $SUDO apt-get install -y curl unzip
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "Installing Python..."
  $SUDO apt-get update
  $SUDO apt-get install -y python3
fi
if ! python3 -c 'import sqlite3; c = sqlite3.connect(":memory:"); c.execute("create virtual table t using fts5(a)")' 2>/dev/null; then
  echo "This Python does not include SQLite full-text search (FTS5), which the search bar needs."
  echo "Update Raspberry Pi OS (sudo apt-get update && sudo apt-get full-upgrade) and run this again."
  exit 1
fi

[[ -f "$APP_SRC/index.html" && -f "$APP_SRC/range-server.py" && -f "$APP_SRC/tools/pmr.py" && -f "$APP_SRC/tools/build-search-index.py" ]] \
  || die "Map source files are missing from $APP_SRC"

mkdir -p "$INSTALL_DIR"
cd "$INSTALL_DIR"

SIZE_BEFORE_KB="$(du -sk "$INSTALL_DIR" | awk '{print $1}')"
AVAIL_KB="$(df -Pk "$INSTALL_DIR" | awk 'NR==2 {print $4}')"
NEED_KB=1500000
if [[ ! -f "$MAP_BASEMAP" ]]; then
  NEED_KB=3500000
fi
if (( AVAIL_KB < NEED_KB )); then
  echo "Not enough free space."
  echo "Need about $(( NEED_KB / 1024 / 1024 + 1 )) GB free. Available: $(( AVAIL_KB / 1024 / 1024 )) GB."
  exit 1
fi

if [[ ! -x ./pmtiles ]]; then
  echo "Downloading the map extract tool..."
  curl -fL --retry 3 -o pmtiles.tgz \
    "https://github.com/protomaps/go-pmtiles/releases/download/v${PMTILES_VERSION}/go-pmtiles_${PMTILES_VERSION}_Linux_arm64.tar.gz"
  tar -xzf pmtiles.tgz pmtiles
  chmod +x pmtiles
  rm -f pmtiles.tgz
fi

find_basemap_build() {
  local days_ago day candidate
  for days_ago in $(seq 0 10); do
    day="$(date -u -d "${days_ago} days ago" +%Y%m%d)"
    candidate="https://build.protomaps.com/${day}.pmtiles"
    if curl -fsI -o /dev/null "$candidate"; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

install_app_files() {
  mkdir -p tools
  install -m 0644 "$APP_SRC/tools/pmr.py" tools/pmr.py
  install -m 0755 "$APP_SRC/tools/build-search-index.py" tools/build-search-index.py
  install -m 0755 "$APP_SRC/range-server.py" range-server.py
  install -m 0644 "$APP_SRC/index.html" index.html
  python3 - "$MAP_TITLE" "$MAP_CENTER" "$MAP_ZOOM" "$MAP_BASEMAP" <<'PY'
import json, sys
title, center, zoom, basemap = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
lon, lat = [float(x) for x in center.split(",")]
cfg = {"title": title, "center": [lon, lat], "zoom": int(zoom), "basemap": basemap}
with open("map-config.json", "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY
}

# ---------- 1. Basemap tiles: reuse if already downloaded ----------
if [[ -f "$MAP_BASEMAP" ]] && ./pmtiles verify "$MAP_BASEMAP" >/dev/null 2>&1; then
  echo "Found the existing map tiles ($MAP_BASEMAP). Reusing them."
else
  if [[ -f "$MAP_BASEMAP" ]]; then
    echo "The existing $MAP_BASEMAP is incomplete or damaged. Downloading it again."
    rm -f "$MAP_BASEMAP"
  fi
  echo "Finding a recent Protomaps basemap build..."
  if ! BUILD_URL="$(find_basemap_build)"; then
    echo "Could not find a recent Protomaps build. Check the internet connection and try again."
    exit 1
  fi
  echo "Downloading map tiles for the configured region..."
  ./pmtiles extract "$BUILD_URL" "$MAP_BASEMAP" --bbox="$MAP_BBOX" --download-threads=4
  ./pmtiles verify "$MAP_BASEMAP"
fi

# ---------- 2. Viewer libraries: reuse if already present ----------
need_viewer=0
for f in maplibre-gl.js maplibre-gl.css pmtiles.js basemaps.js; do
  [[ -s "$f" ]] || need_viewer=1
done
if [[ "$need_viewer" == 1 ]]; then
  echo "Downloading the offline map viewer..."
  curl -fL --retry 3 -o maplibre-gl.js "https://unpkg.com/maplibre-gl@${MAPLIBRE_VERSION}/dist/maplibre-gl.js"
  curl -fL --retry 3 -o maplibre-gl.css "https://unpkg.com/maplibre-gl@${MAPLIBRE_VERSION}/dist/maplibre-gl.css"
  curl -fL --retry 3 -o pmtiles.js "https://unpkg.com/pmtiles@${PMTILES_JS_VERSION}/dist/pmtiles.js"
  curl -fL --retry 3 -o basemaps.tgz "https://registry.npmjs.org/@protomaps/basemaps/-/basemaps-${BASEMAPS_VERSION}.tgz"
  tar -xzf basemaps.tgz package/dist/basemaps.js
  mv package/dist/basemaps.js basemaps.js
  rm -rf package basemaps.tgz
else
  echo "Found the existing map viewer files. Reusing them."
fi
if [[ ! -d fonts || ! -d sprites || -z "$(ls -A fonts 2>/dev/null)" ]]; then
  echo "Downloading map fonts and icons..."
  curl -fL --retry 3 -o basemaps-assets.zip "https://github.com/protomaps/basemaps-assets/archive/refs/heads/main.zip"
  rm -rf basemaps-assets-main fonts sprites
  unzip -q basemaps-assets.zip
  mkdir -p fonts sprites
  cp -a basemaps-assets-main/fonts/. fonts/
  cp -a basemaps-assets-main/sprites/v4/. sprites/
  rm -rf basemaps-assets-main basemaps-assets.zip
fi

echo "Downloading the contour-line plugin..."
curl -fL --retry 3 -o contour.tgz "https://registry.npmjs.org/maplibre-contour/-/maplibre-contour-${CONTOUR_VERSION}.tgz"
tar -xzf contour.tgz package/dist/index.min.js
mv package/dist/index.min.js maplibre-contour.js
rm -rf package contour.tgz

# ---------- 3. Elevation data for hillshade and contours ----------
if [[ -f terrain.pmtiles ]] && ./pmtiles verify terrain.pmtiles >/dev/null 2>&1 && \
   [[ "$(./pmtiles show terrain.pmtiles | awk '/max zoom/ {print $3}')" == "$TERRAIN_MAXZOOM" ]]; then
  echo "Found existing elevation data (terrain.pmtiles). Reusing it."
else
  echo "Downloading elevation data for terrain shading and contour lines..."
  rm -f terrain.pmtiles terrain-low.pmtiles terrain-region.pmtiles
  ./pmtiles extract --maxzoom=5 "$MAPTERHORN" terrain-low.pmtiles --download-threads=4
  ./pmtiles extract --bbox="$MAP_TERRAIN_BBOX" --minzoom=6 --maxzoom="$TERRAIN_MAXZOOM" "$MAPTERHORN" terrain-region.pmtiles --download-threads=4
  ./pmtiles merge terrain-low.pmtiles terrain-region.pmtiles terrain.pmtiles
  rm -f terrain-low.pmtiles terrain-region.pmtiles
  ./pmtiles verify terrain.pmtiles
fi

# ---------- 4. Copy the viewer, server, and index builder ----------
install_app_files

# ---------- 5. Address data and search index ----------
if [[ -f search-index.sqlite ]] && python3 -c 'import sqlite3, sys; c = sqlite3.connect("file:search-index.sqlite?mode=ro", uri=True); sys.exit(0 if c.execute("select count(*) from items").fetchone()[0] > 0 else 1)' 2>/dev/null && [[ "${REBUILD_SEARCH:-0}" != 1 ]]; then
  echo "Found the existing search index. Reusing it. (Run with REBUILD_SEARCH=1 to rebuild it.)"
else
  mkdir -p address-data
  echo "Downloading street address data (OpenAddresses)..."
  ADDR_FILES=()
  OA_FAILED=0
  for src in $MAP_OA_SOURCES; do
    out="address-data/$(echo "$src" | tr '/' '-').pmtiles"
    if [[ -s "$out" ]] && ./pmtiles verify "$out" >/dev/null 2>&1; then
      ADDR_FILES+=("$out")
      continue
    fi
    url="$(python3 - "$OA_API" "$src" << 'PYURL' || true
import json, sys, urllib.request
api, src = sys.argv[1], sys.argv[2]
def get(u):
    with urllib.request.urlopen(u, timeout=60) as r:
        return json.load(r)
try:
    rows = get(api + "/data?source=" + src)
    rows = [r for r in rows if r.get("source") == src and r.get("layer") == "addresses"]
    if not rows:
        sys.exit(1)
    job = get(api + "/data/%d" % rows[0]["id"])["job"]
    info = get(api + "/job/%d" % job)
    print(info.get("pmtiles_url") or "")
except Exception:
    sys.exit(1)
PYURL
)"
    if [[ -z "$url" ]]; then
      echo "  Could not find address data for $src. Skipping it."
      OA_FAILED=$((OA_FAILED + 1))
      continue
    fi
    echo "  $src"
    if curl -fL --retry 3 -o "$out.part" "$url"; then
      mv "$out.part" "$out"
      ADDR_FILES+=("$out")
    else
      echo "  Download failed for $src. Skipping it."
      rm -f "$out.part"
      OA_FAILED=$((OA_FAILED + 1))
    fi
  done
  if (( ${#ADDR_FILES[@]} == 0 )); then
    echo "No address data could be downloaded. Search will still find towns, landmarks, and roads."
  fi
  echo "Building the search index. This can take several minutes on a Pi..."
  MAP_BBOX="$MAP_BBOX" python3 tools/build-search-index.py search-index.sqlite "$MAP_BASEMAP" "${ADDR_FILES[@]}"
  rm -rf address-data
fi

# ---------- 6. Map server service ----------
echo "Setting the map server to start automatically on boot..."
$SUDO tee /etc/systemd/system/offline-map.service >/dev/null << UNIT
[Unit]
Description=WOPR offline map
After=network.target

[Service]
Type=simple
User=${LOGIN_USER}
WorkingDirectory=${INSTALL_DIR}
Environment=MAP_BBOX=${MAP_BBOX}
ExecStart=/usr/bin/python3 ${INSTALL_DIR}/range-server.py ${PORT} ${INSTALL_DIR}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

if wopr_have_systemd; then
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable offline-map.service >/dev/null 2>&1 || true
  $SUDO systemctl restart offline-map.service
  sleep 2
fi

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R "$LOGIN_USER:$LOGIN_USER" "$INSTALL_DIR"
fi
wopr_allow_ufw "$PORT"
IP="$(wopr_lan_ip)"
SIZE_AFTER_KB="$(du -sk "$INSTALL_DIR" | awk '{print $1}')"
echo
if wopr_have_systemd && systemctl is-active --quiet offline-map.service; then
  echo "The offline map with search and terrain is running."
else
  echo "The map server was installed. If it is not running, check: sudo systemctl status offline-map"
fi
echo "On this Pi, open:        http://localhost:${PORT}"
echo "On another device, open: http://${IP}:${PORT}"
echo
echo "Search: type an address, town, landmark, road, or trail in the box at the top left."
echo "Layers: use Streets, Terrain, or Off-road under the search box."
echo "Folder size now: $(( SIZE_AFTER_KB / 1024 )) MB (was $(( SIZE_BEFORE_KB / 1024 )) MB)."
if [[ -f terrain.pmtiles ]]; then
  echo "Elevation data: $(( $(stat -c %s terrain.pmtiles) / 1000000 )) MB."
fi
if [[ -f search-index.sqlite ]]; then
  echo "Search index:   $(( $(stat -c %s search-index.sqlite) / 1000000 )) MB."
fi
