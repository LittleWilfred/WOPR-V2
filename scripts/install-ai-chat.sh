#!/usr/bin/env bash
# Install Ollama, the llama3.2:1b model, and Open WebUI for browser chat.
# Ollama listens on 11434. Open WebUI listens on 3000.
#
# Safe to run again. An existing Open WebUI secret and container data volume
# are kept.
#
# Run:  bash scripts/install-ai-chat.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

OLLAMA_MODEL="${OLLAMA_MODEL:-llama3.2:1b}"
WEBUI_PORT="${OPEN_WEBUI_PORT:-3000}"
NEED_KB=11000000

wopr_init_priv
wopr_require_pi
LOGIN_USER="$(wopr_login_user)"
[[ -n "$LOGIN_USER" ]] || die "Could not determine the login user. Set WOPR_USER."
INSTALL_DIR="${WOPR_AI_DIR:-$(eval echo "~${LOGIN_USER}")/wopr-ai}"

if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  say "Installing download tools"
  $SUDO apt-get update
  $SUDO apt-get install -y curl openssl
fi

mkdir -p "$INSTALL_DIR"
AVAIL_KB="$(df -Pk "$INSTALL_DIR" | awk 'NR==2 {print $4}')"
if (( AVAIL_KB < NEED_KB )); then
  die "Not enough free space for Ollama and Open WebUI. Need about 11 GB free. Available: $(( AVAIL_KB / 1024 / 1024 )) GB."
fi

say "Installing Ollama"
if ! command -v ollama >/dev/null 2>&1; then
  curl -fsSL https://ollama.com/install.sh | sh
fi

say "Making Ollama reachable from other devices on the local network"
$SUDO mkdir -p /etc/systemd/system/ollama.service.d
$SUDO tee /etc/systemd/system/ollama.service.d/override.conf >/dev/null << 'OLLAMA_OVERRIDE'
[Service]
Environment="OLLAMA_HOST=0.0.0.0:11434"
OLLAMA_OVERRIDE

if wopr_have_systemd; then
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now ollama
  $SUDO systemctl restart ollama
fi

say "Downloading the ${OLLAMA_MODEL} model"
ollama pull "$OLLAMA_MODEL"

say "Installing Docker for Open WebUI"
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | $SUDO sh
fi
if wopr_have_systemd; then
  $SUDO systemctl enable --now docker
fi

SECRET_FILE="${INSTALL_DIR}/open-webui-secret"
if [[ ! -f "$SECRET_FILE" ]]; then
  umask 077
  openssl rand -hex 32 > "$SECRET_FILE"
  chmod 600 "$SECRET_FILE"
fi
SECRET="$(cat "$SECRET_FILE")"

say "Starting Open WebUI on port ${WEBUI_PORT}"
if $SUDO docker inspect open-webui >/dev/null 2>&1; then
  echo "Existing open-webui container found. Recreating it with the saved secret and data volume."
  $SUDO docker rm -f open-webui >/dev/null 2>&1 || true
fi
$SUDO docker run -d \
  --network=host \
  -e OLLAMA_BASE_URL=http://127.0.0.1:11434 \
  -e PORT="${WEBUI_PORT}" \
  -e WEBUI_SECRET_KEY="${SECRET}" \
  -v open-webui:/app/backend/data \
  --name open-webui \
  --restart always \
  ghcr.io/open-webui/open-webui:main

if [[ "$(id -u)" -eq 0 ]]; then
  chown -R "$LOGIN_USER:$LOGIN_USER" "$INSTALL_DIR"
fi
wopr_allow_ufw "$WEBUI_PORT"
IP="$(wopr_lan_ip)"
echo
echo "Open WebUI chat is running."
echo "On this Pi, open:        http://localhost:${WEBUI_PORT}"
echo "On another device, open: http://${IP}:${WEBUI_PORT}"
echo "The first visit asks you to create a local account."
echo "Then choose the ${OLLAMA_MODEL} model."
echo "Open WebUI secret file:  ${SECRET_FILE}"
echo
echo "To chat in the terminal instead: ollama run ${OLLAMA_MODEL}"
