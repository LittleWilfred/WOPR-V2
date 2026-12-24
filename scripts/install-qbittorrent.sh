#!/usr/bin/env bash
# Install qBittorrent on a Raspberry Pi 5.
# Serves the web page on port 8082. Starts on boot.
# Saves downloads in /srv/qbittorrent/downloads.
# Sets a web login password on first install. A password you already set is left alone.
#
# Run:  bash scripts/install-qbittorrent.sh
# Other port:  QBT_WEBUI_PORT=8083 bash scripts/install-qbittorrent.sh

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

PORT="${QBT_WEBUI_PORT:-8082}"
SERVICE_USER=qbittorrent
PROFILE=/var/lib/qbittorrent
DOWNLOAD_DIR=/srv/qbittorrent/downloads
UNIT=/etc/systemd/system/qbittorrent.service
LOGIN_FILE=/root/qbittorrent-login.txt
CONF="${PROFILE}/qBittorrent/config/qBittorrent.conf"

wopr_require_pi
wopr_require_apt

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  die "QBT_WEBUI_PORT must be a port number from 1 to 65535."
fi
if [[ "$WOPR_RESERVED_PORTS" == *" $PORT "* && "$PORT" != "8082" ]]; then
  die "Port $PORT is already used by another app on this Pi. Pick another port, for example QBT_WEBUI_PORT=8083."
fi

if [[ $(id -u) -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required."
  exec sudo -E bash "$0" "$@"
fi
LOGIN_USER="$(wopr_login_user)"

port_owner() {
  ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" { print; exit }'
}

if port_owner | grep -q .; then
  if ! port_owner | grep -q qbittorrent; then
    die "Port $PORT is already in use by something else:
$(port_owner)
Pick another port, for example: QBT_WEBUI_PORT=8083 bash scripts/install-qbittorrent.sh"
  fi
fi

say "Installing qbittorrent-nox"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y qbittorrent-nox curl python3

if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  say "Creating the $SERVICE_USER service account"
  adduser --system --group --home "$PROFILE" --no-create-home "$SERVICE_USER"
fi

install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$PROFILE"
install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 2775 /srv/qbittorrent "$DOWNLOAD_DIR"

if [[ -n "${LOGIN_USER:-}" ]] && id "$LOGIN_USER" >/dev/null 2>&1; then
  usermod -aG "$SERVICE_USER" "$LOGIN_USER" || true
fi

say "Writing the startup service on port $PORT"
cat > "$UNIT" <<UNIT
[Unit]
Description=qBittorrent web UI
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
ExecStart=/usr/bin/qbittorrent-nox --confirm-legal-notice --webui-port=${PORT} --profile=${PROFILE}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

chown -R "$SERVICE_USER:$SERVICE_USER" "$PROFILE" "$DOWNLOAD_DIR" /srv/qbittorrent

systemctl daemon-reload
systemctl enable qbittorrent.service
systemctl restart qbittorrent.service

say "Waiting for the web page"
ready=0
for _ in $(seq 1 40); do
  if curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 1
done
if [[ "$ready" -ne 1 ]]; then
  die "qBittorrent did not start. Check: sudo journalctl -u qbittorrent -n 50 --no-pager"
fi

password_is_set() {
  [[ -f "$CONF" ]] && grep -q 'Password_PBKDF2' "$CONF"
}

if password_is_set && [[ -f "$LOGIN_FILE" ]]; then
  say "A web password is already set. Leaving it unchanged."
elif password_is_set; then
  warn "A web password is already set, but $LOGIN_FILE is missing. The existing password was not changed."
else
  say "Setting the web login password"
  TEMP=""
  for _ in $(seq 1 20); do
    TEMP="$(journalctl -u qbittorrent -b --no-pager -o cat 2>/dev/null | sed -n 's/.*temporary password is provided for this session: //p' | tail -n 1 | tr -d '\r')"
    [[ -n "$TEMP" ]] && break
    sleep 1
  done
  [[ -n "$TEMP" ]] || die "Could not read the temporary qBittorrent password from the service log."

  NEW_PASS="$(python3 - << 'PY'
import secrets, string
alphabet = string.ascii_letters + string.digits
print("".join(secrets.choice(alphabet) for _ in range(16)))
PY
)"

  COOKIE="$(mktemp)"
  login="$(curl -s -c "$COOKIE" --data-urlencode "username=admin" --data-urlencode "password=${TEMP}" "http://127.0.0.1:${PORT}/api/v2/auth/login" || true)"
  if [[ "$login" != "Ok." ]]; then
    rm -f "$COOKIE"
    die "Could not sign in to qBittorrent to set the password."
  fi

  prefs="$(python3 - "$NEW_PASS" "$DOWNLOAD_DIR" << 'PY'
import json, sys
print(json.dumps({"web_ui_password": sys.argv[1], "save_path": sys.argv[2]}))
PY
)"
  set_code="$(curl -s -o /dev/null -w '%{http_code}' -b "$COOKIE" --data-urlencode "json=${prefs}" "http://127.0.0.1:${PORT}/api/v2/app/setPreferences" || true)"
  rm -f "$COOKIE"
  if [[ "$set_code" != "200" ]]; then
    die "qBittorrent did not accept the new password."
  fi
  check="$(curl -s -o /dev/null -w '%{http_code}' --data-urlencode "username=admin" --data-urlencode "password=${NEW_PASS}" "http://127.0.0.1:${PORT}/api/v2/auth/login" || true)"
  if [[ "$check" != "200" ]]; then
    die "The new qBittorrent password was not accepted at login."
  fi

  umask 077
  cat > "$LOGIN_FILE" <<LOGIN
username=admin
password=${NEW_PASS}
url=http://127.0.0.1:${PORT}
LOGIN
  chmod 600 "$LOGIN_FILE"
  systemctl restart qbittorrent.service
fi

SUDO=""
wopr_allow_ufw "$PORT"

IP="$(wopr_lan_ip)"
echo
echo "qBittorrent is installed."
echo "Open:  http://${IP}:${PORT}"
echo "Username: admin"
echo "Password location: ${LOGIN_FILE} (root only)"
echo "Downloads go to ${DOWNLOAD_DIR}"
echo "Change the password in the web page under Tools, Options, Web UI."
echo
echo "Check it later with:"
echo "  sudo systemctl status qbittorrent --no-pager"
echo "  sudo journalctl -u qbittorrent -n 50 --no-pager"
