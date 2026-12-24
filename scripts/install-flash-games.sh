#!/usr/bin/env bash
# Flash games library for a Raspberry Pi 5.
# Serves the library on port 8097. Downloads the official Ruffle self-hosted
# web release at install time. Set RUFFLE_ZIP to a local zip for offline installs.
#
# Safe to run again. Existing .swf files are kept.
#
# Run:  bash scripts/install-flash-games.sh
# Other port:  FLASH_GAMES_PORT=8098 bash scripts/install-flash-games.sh
# Offline Ruffle:  RUFFLE_ZIP=/path/to/ruffle-0.8.0-web-selfhosted.zip bash scripts/install-flash-games.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_SRC="$REPO_ROOT/apps/flash-games"

PORT="${FLASH_GAMES_PORT:-8097}"
UPLOAD="${FLASH_GAMES_UPLOAD:-1}"
APP_DIR=/opt/flash-games
GAMES_DIR=/srv/flash-games/games
SERVICE=flash-games.service
UNIT_FILE=/etc/systemd/system/${SERVICE}
SVC_USER=flash-games
SMB_DROPIN=/etc/samba/smb.conf.d/flashgames.conf
RUFFLE_VERSION="${RUFFLE_VERSION:-0.8.0}"
RUFFLE_URL="${RUFFLE_URL:-https://github.com/ruffle-rs/ruffle/releases/download/v${RUFFLE_VERSION}/ruffle-${RUFFLE_VERSION}-web-selfhosted.zip}"
RUFFLE_SHA256="${RUFFLE_SHA256:-9c08a0220a79dbe410435499d576d7ce6d0f146b4691ceb1e4e4d46ed2cf0bc4}"

wopr_init_priv

echo "WOPR Flash Games installer"
echo "  Port: $PORT"

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then
  die "Port must be a number between 1024 and 65535 (got '$PORT')."
fi
if [[ "$WOPR_RESERVED_PORTS" == *" $PORT "* && "$PORT" != "8097" ]]; then
  die "Port $PORT is used by another WOPR app. Use 8097, or set FLASH_GAMES_PORT to a free port."
fi
case "$UPLOAD" in 0|1) ;; *) die "FLASH_GAMES_UPLOAD must be 0 or 1." ;; esac

wopr_require_pi

if ! command -v python3 >/dev/null 2>&1; then
  say "Installing Python 3"
  $SUDO apt-get update -qq || true
  $SUDO apt-get install -y python3 || die "Python 3 is required and could not be installed."
fi
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' || die "Python 3.7 or newer is required."

LOGIN_USER="$(wopr_login_user)"

[[ -f "$APP_SRC/server.py" && -f "$APP_SRC/index.html" && -f "$APP_SRC/play.html" ]] \
  || die "Flash games source files are missing from $APP_SRC"
[[ -f "$APP_SRC/chess/chess.js" && -f "$APP_SRC/chess/index.html" && -f "$APP_SRC/pi-paddle.swf" ]] \
  || die "Chess or Pi Paddle files are missing from $APP_SRC"

if wopr_port_busy "$PORT"; then
  if wopr_port_cmdline_has "$PORT" "$APP_DIR/server.py"; then
    echo "  Port $PORT: already used by WOPR Flash Games (updating it)."
  else
    die "Port $PORT is already used by another program. Nothing was installed or changed."
  fi
else
  echo "  Port $PORT: free."
fi

say "Creating the game server account (no login)"
if ! id -u "$SVC_USER" >/dev/null 2>&1; then
  NOLOGIN=/usr/sbin/nologin; [[ -x "$NOLOGIN" ]] || NOLOGIN=/sbin/nologin; [[ -x "$NOLOGIN" ]] || NOLOGIN=/bin/false
  $SUDO useradd --system --home-dir /srv/flash-games --no-create-home --shell "$NOLOGIN" --user-group "$SVC_USER"
fi

say "Installing game library files to $APP_DIR"
$SUDO mkdir -p "$APP_DIR/ruffle" "$APP_DIR/chess"
$SUDO install -m 0755 -o root -g root "$APP_SRC/server.py" "$APP_DIR/server.py"
$SUDO install -m 0644 -o root -g root "$APP_SRC/index.html" "$APP_DIR/index.html"
$SUDO install -m 0644 -o root -g root "$APP_SRC/play.html" "$APP_DIR/play.html"
$SUDO install -m 0644 -o root -g root "$APP_SRC/chess/chess.js" "$APP_DIR/chess/chess.js"
$SUDO install -m 0644 -o root -g root "$APP_SRC/chess/index.html" "$APP_DIR/chess/index.html"
$SUDO install -m 0644 -o root -g root "$APP_SRC/pi-paddle.swf" "$APP_DIR/pi-paddle.swf"

python3 -c "import py_compile; py_compile.compile('$APP_DIR/server.py', cfile='/tmp/flash-games-check.pyc', doraise=True)" \
  || die "The game server file failed its syntax check."
$SUDO rm -rf "$APP_DIR/__pycache__"; rm -f /tmp/flash-games-check.pyc

say "Installing the Ruffle Flash emulator"
RTMP="$(mktemp -d)"
ZIP_PATH="$RTMP/ruffle.zip"
if [[ -n "${RUFFLE_ZIP:-}" ]]; then
  [[ -f "$RUFFLE_ZIP" ]] || die "RUFFLE_ZIP is set but the file was not found: $RUFFLE_ZIP"
  cp "$RUFFLE_ZIP" "$ZIP_PATH"
  echo "Using local Ruffle zip: $RUFFLE_ZIP"
else
  if [[ -f "$APP_DIR/ruffle/ruffle.js" && "${RUFFLE_FORCE_DOWNLOAD:-0}" != "1" ]]; then
    echo "Ruffle is already installed. Keeping it. Set RUFFLE_FORCE_DOWNLOAD=1 to download again."
    ZIP_PATH=""
  else
    command -v curl >/dev/null 2>&1 || { $SUDO apt-get update -qq && $SUDO apt-get install -y curl; }
    echo "Downloading Ruffle ${RUFFLE_VERSION} from the official release..."
    curl -fL --retry 3 -o "$ZIP_PATH" "$RUFFLE_URL" || die "Could not download Ruffle. For an offline install, set RUFFLE_ZIP to a local copy of ruffle-${RUFFLE_VERSION}-web-selfhosted.zip"
  fi
fi

if [[ -n "$ZIP_PATH" ]]; then
  if [[ -z "${RUFFLE_ZIP:-}" ]]; then
    echo "${RUFFLE_SHA256}  ${ZIP_PATH}" | sha256sum -c - || die "Ruffle download failed the SHA-256 check."
  fi
  python3 - "$ZIP_PATH" "$RTMP/out" <<'PY' || die "Could not unpack Ruffle."
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])
PY
  # Official zips may unpack into a top-level folder or as flat files.
  RUFFLE_SRC="$RTMP/out"
  if [[ ! -f "$RUFFLE_SRC/ruffle.js" ]]; then
    found="$(find "$RTMP/out" -name ruffle.js -print -quit || true)"
    [[ -n "$found" ]] || die "Ruffle files are missing after unpacking."
    RUFFLE_SRC="$(dirname "$found")"
  fi
  $SUDO rm -rf "$APP_DIR/ruffle"
  $SUDO mkdir -p "$APP_DIR/ruffle"
  while IFS= read -r -d '' f; do
    case "$f" in *.map) continue ;; esac
    rel="${f#"$RUFFLE_SRC"/}"
    $SUDO mkdir -p "$APP_DIR/ruffle/$(dirname "$rel")"
    $SUDO install -m 0644 -o root -g root "$f" "$APP_DIR/ruffle/$rel"
  done < <(find "$RUFFLE_SRC" -type f -print0)
fi
rm -rf "$RTMP"
[[ -f "$APP_DIR/ruffle/ruffle.js" ]] || die "Ruffle files are missing after unpacking."
RUFFLE_VER="$(python3 -c "import json;print(json.load(open('$APP_DIR/ruffle/package.json'))['version'])" 2>/dev/null || true)"
echo "Ruffle ${RUFFLE_VER:-installed} is in $APP_DIR/ruffle"

say "Preparing the games folder $GAMES_DIR"
$SUDO mkdir -p "$GAMES_DIR"
$SUDO install -m 0664 "$APP_DIR/pi-paddle.swf" "$GAMES_DIR/pi-paddle.swf"
$SUDO chgrp -R "$SVC_USER" /srv/flash-games
if [[ -n "$LOGIN_USER" ]] && id -u "$LOGIN_USER" >/dev/null 2>&1; then
  $SUDO chown -R "$LOGIN_USER" "$GAMES_DIR"
  $SUDO chgrp "$SVC_USER" "$GAMES_DIR"
  $SUDO usermod -a -G "$SVC_USER" "$LOGIN_USER" || true
fi
$SUDO chmod 2775 "$GAMES_DIR"
$SUDO find "$GAMES_DIR" -maxdepth 1 -type f -name '*.swf' -exec chgrp "$SVC_USER" {} + -exec chmod 0664 {} + 2>/dev/null || true
$SUDO chmod 0755 /srv/flash-games
COUNT="$(find "$GAMES_DIR" -maxdepth 1 -type f -iname '*.swf' ! -name 'pi-paddle.swf' | wc -l)"
echo "Your own .swf files in the folder: $COUNT"

STARTED=0
if wopr_have_systemd; then
  say "Installing and starting $SERVICE (starts on every boot)"
  $SUDO tee "$UNIT_FILE" >/dev/null <<UNIT
[Unit]
Description=WOPR Flash Games library (Ruffle) on port ${PORT}
After=network.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
Environment=FLASH_GAMES_PORT=${PORT}
Environment=FLASH_GAMES_BIND=0.0.0.0
Environment=FLASH_GAMES_APP=${APP_DIR}
Environment=FLASH_GAMES_DIR=${GAMES_DIR}
Environment=FLASH_GAMES_UPLOAD=${UPLOAD}
ExecStart=/usr/bin/python3 ${APP_DIR}/server.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${GAMES_DIR}
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
UNIT
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable "$SERVICE" >/dev/null 2>&1 || warn "Could not enable $SERVICE at boot."
  $SUDO systemctl restart "$SERVICE" || warn "The game service did not start. See: journalctl -u $SERVICE -n 50 --no-pager"
  STARTED=1
else
  warn "systemd is not running here, so the boot service was not started. Start the game server manually with:"
  warn "  sudo -u $SVC_USER env FLASH_GAMES_PORT=$PORT FLASH_GAMES_APP=$APP_DIR FLASH_GAMES_DIR=$GAMES_DIR python3 $APP_DIR/server.py"
fi

SHARE_OK=0
if command -v smbd >/dev/null 2>&1 && [[ -f /etc/samba/smb.conf ]]; then
  say "Samba is installed: sharing the games folder as 'flashgames'"
  $SUDO mkdir -p /etc/samba/smb.conf.d
  if ! grep -qE '^[[:space:]]*include[[:space:]]*=[[:space:]]*/etc/samba/smb\.conf\.d/flashgames\.conf[[:space:]]*$' /etc/samba/smb.conf; then
    printf '\n# Added by install-flash-games.sh\ninclude = /etc/samba/smb.conf.d/flashgames.conf\n' | $SUDO tee -a /etc/samba/smb.conf >/dev/null
  fi
  {
    echo "# Added by install-flash-games.sh - share for copying .swf files to the Flash games library"
    echo "[flashgames]"
    echo "   comment = Flash games for the Pi library (.swf files)"
    echo "   path = ${GAMES_DIR}"
    echo "   browseable = yes"
    echo "   read only = no"
    echo "   guest ok = no"
    echo "   force group = ${SVC_USER}"
    echo "   create mask = 0664"
    echo "   directory mask = 2775"
    if [[ -n "$LOGIN_USER" ]]; then
      echo "   valid users = ${LOGIN_USER}"
      echo "   force user = ${LOGIN_USER}"
    fi
  } | $SUDO tee "$SMB_DROPIN" >/dev/null
  if command -v testparm >/dev/null 2>&1 && ! $SUDO testparm -s >/dev/null 2>&1; then
    warn "Samba reported a problem with its configuration. Check: testparm"
  else
    if systemctl is-active --quiet smbd 2>/dev/null; then
      $SUDO smbcontrol smbd reload-config >/dev/null 2>&1 || $SUDO systemctl reload smbd >/dev/null 2>&1 || true
    fi
    SHARE_OK=1
  fi
else
  echo ""
  echo "Samba is not installed, so no Windows network share was added."
  echo "You can still copy .swf files into $GAMES_DIR or upload them on the library page."
fi

wopr_allow_ufw "$PORT"

if (( STARTED )); then
  OK=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if python3 - "$PORT" <<'PY' 2>/dev/null
import sys, urllib.request
r = urllib.request.urlopen("http://127.0.0.1:%s/api/games" % sys.argv[1], timeout=2)
sys.exit(0 if r.status == 200 else 1)
PY
    then OK=1; break; fi
    sleep 1
  done
  if (( OK )); then
    echo "The game library is responding on port $PORT."
  else
    warn "The game library is not responding yet. Check: sudo systemctl status $SERVICE --no-pager"
  fi
fi

IP="$(wopr_lan_ip)"
SHARE_LINE=""
if (( SHARE_OK )); then
  SHARE_LINE="  Windows network share:  \\\\${IP}\\flashgames   (sign in as ${LOGIN_USER:-your Pi user})"
fi
cat <<EOF

Done.

Open the Flash games library from any device on your network:
  http://${IP}:${PORT}

On the Pi itself:
  http://localhost:${PORT}

Chess (HTML5 game, not Flash):  http://${IP}:${PORT}/chess
  - Play vs computer, or two players on one device.
  - Two devices: one taps "Create LAN game" and shares the 4-letter code;
    the other opens http://${IP}:${PORT}/chess and enters the code.

Add your own Flash games (.swf files you own or that are free to share):
  Folder on the Pi:       ${GAMES_DIR}
${SHARE_LINE}
  Or use "Choose .swf files" on the library page.

Useful commands:
  sudo systemctl status flash-games --no-pager
  sudo systemctl restart flash-games
  sudo journalctl -u flash-games -n 50 --no-pager
EOF
