#!/usr/bin/env bash
# Install the WOPR dashboard on a Raspberry Pi 5.
# Serves http://<pi-ip>:8088 and keeps customizations in /var/lib/pi-dashboard.
#
# Safe to run again. Existing config.json and wallpapers are never overwritten.
#
# Run:  bash scripts/install-dashboard.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_SRC="$REPO_ROOT/apps/dashboard"

PORT="${PI_DASHBOARD_PORT:-8088}"
APP_DIR=/opt/pi-dashboard
DATA_DIR=/var/lib/pi-dashboard
SERVICE=pi-dashboard.service
UNIT_FILE=/etc/systemd/system/${SERVICE}
SVC_USER=pi-dashboard

wopr_init_priv

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then
  die "Port must be a number between 1024 and 65535 (got '$PORT')."
fi
if [[ "$WOPR_RESERVED_PORTS" == *" $PORT "* && "$PORT" != "8088" ]]; then
  die "Port $PORT is already used by another WOPR app. Pick another port, e.g. PI_DASHBOARD_PORT=8089"
fi

wopr_require_pi

if ! command -v python3 >/dev/null 2>&1; then
  say "Installing Python 3"
  $SUDO apt-get update -qq || true
  $SUDO apt-get install -y python3 || die "Python 3 is required and could not be installed."
fi
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' || die "Python 3.7 or newer is required."

[[ -f "$APP_SRC/server.py" && -f "$APP_SRC/index.html" && -f "$APP_SRC/defaults.json" ]] \
  || die "Dashboard source files are missing from $APP_SRC"

if wopr_port_busy "$PORT"; then
  if wopr_port_cmdline_has "$PORT" "$APP_DIR/server.py"; then
    echo "Port $PORT: already used by the WOPR dashboard (updating it)."
  elif wopr_have_systemd && systemctl is-active --quiet "$SERVICE"; then
    echo "Port $PORT: dashboard service is already active (updating it)."
  else
    die "Port $PORT is already in use by another program. Choose a free port, e.g. PI_DASHBOARD_PORT=8089"
  fi
fi

say "Creating the dashboard service account (no login)"
if ! id -u "$SVC_USER" >/dev/null 2>&1; then
  NOLOGIN=/usr/sbin/nologin; [[ -x "$NOLOGIN" ]] || NOLOGIN=/sbin/nologin; [[ -x "$NOLOGIN" ]] || NOLOGIN=/bin/false
  $SUDO useradd --system --home-dir "$DATA_DIR" --no-create-home --shell "$NOLOGIN" --user-group "$SVC_USER"
fi

say "Installing dashboard files to $APP_DIR"
$SUDO mkdir -p "$APP_DIR" "$DATA_DIR/wallpapers"
$SUDO install -m 0755 -o root -g root "$APP_SRC/server.py" "$APP_DIR/server.py"
$SUDO install -m 0644 -o root -g root "$APP_SRC/index.html" "$APP_DIR/index.html"
$SUDO install -m 0644 -o root -g root "$APP_SRC/defaults.json" "$APP_DIR/defaults.json"

python3 -c "import py_compile; py_compile.compile('$APP_DIR/server.py', cfile='/tmp/pi-dashboard-check.pyc', doraise=True)" \
  || die "The dashboard server file failed its syntax check."
$SUDO rm -rf "$APP_DIR/__pycache__"
rm -f /tmp/pi-dashboard-check.pyc

say "Preparing saved settings in $DATA_DIR"
if [[ -f "$DATA_DIR/config.json" ]]; then
  echo "Existing dashboard settings found. Keeping them unchanged."
else
  $SUDO install -m 0644 "$APP_DIR/defaults.json" "$DATA_DIR/config.json"
  echo "Created default settings for the WOPR services."
fi
$SUDO chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
$SUDO chmod 0755 "$DATA_DIR" "$DATA_DIR/wallpapers"
$SUDO chmod 0644 "$DATA_DIR/config.json"

STARTED=0
if wopr_have_systemd; then
  say "Installing and starting $SERVICE (starts on every boot)"
  $SUDO tee "$UNIT_FILE" >/dev/null <<UNIT
[Unit]
Description=WOPR dashboard on port ${PORT}
After=network.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
Environment=PI_DASHBOARD_PORT=${PORT}
Environment=PI_DASHBOARD_BIND=0.0.0.0
Environment=PI_DASHBOARD_DATA=${DATA_DIR}
ExecStart=/usr/bin/python3 ${APP_DIR}/server.py
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR}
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
  $SUDO systemctl restart "$SERVICE" || warn "The dashboard service did not start. See: journalctl -u $SERVICE -n 50 --no-pager"
  STARTED=1
else
  warn "systemd is not running here, so the boot service was not started. Start the dashboard manually with:"
  warn "  sudo -u $SVC_USER env PI_DASHBOARD_PORT=$PORT PI_DASHBOARD_DATA=$DATA_DIR python3 $APP_DIR/server.py"
fi

wopr_allow_ufw "$PORT"

if (( STARTED )); then
  OK=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if python3 - "$PORT" <<'PY' 2>/dev/null
import sys, urllib.request
r = urllib.request.urlopen("http://127.0.0.1:%s/" % sys.argv[1], timeout=2)
sys.exit(0 if r.status == 200 else 1)
PY
    then OK=1; break; fi
    sleep 1
  done
  if (( OK )); then
    echo "The dashboard is responding on port $PORT."
  else
    warn "The dashboard is not responding yet. Check: sudo systemctl status $SERVICE --no-pager"
  fi
fi

IP="$(wopr_lan_ip)"
cat <<EOF

Done.

Open the WOPR dashboard from any device on your network:
  http://${IP}:${PORT}

On the Pi itself:
  http://localhost:${PORT}

Click "Customize" to change the title, links, order, colors, wallpaper,
and troubleshooting text. Changes are saved on the Pi for every device.

Useful commands:
  sudo systemctl status pi-dashboard --no-pager
  sudo systemctl restart pi-dashboard
  sudo journalctl -u pi-dashboard -n 50 --no-pager
EOF
