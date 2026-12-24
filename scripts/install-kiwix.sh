#!/usr/bin/env bash
# Install Kiwix and a small offline reference library on a Raspberry Pi 5,
# then serve it on port 8080 for other devices on the local network.
#
# Contents, about 5.7 GB total:
#   Simple English Wiktionary, Ready.gov, post-disaster, water, food, knots,
#   medical guides, WikiMed, Appropedia, Energypedia, Engineering and Outdoors
#   Stack Exchange.
#
# Safe to run again. Existing ZIM files are reused.
#
# Run:  bash scripts/install-kiwix.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

KIWIX_VERSION="${KIWIX_VERSION:-3.8.2}"
TOOLS_URL="https://download.kiwix.org/release/kiwix-tools/kiwix-tools_linux-aarch64-${KIWIX_VERSION}.tar.gz"
PORT="${KIWIX_PORT:-8080}"
NEED_KB=7000000

ZIMS=(
  "https://download.kiwix.org/zim/wiktionary/wiktionary_en-simple_all_nopic_2026-10.zim"
  "https://download.kiwix.org/zim/zimit/ready.gov_en_all_2026-10.zim"
  "https://download.kiwix.org/zim/other/zimgit-post-disaster_en_2024-05.zim"
  "https://download.kiwix.org/zim/other/zimgit-water_en_2024-08.zim"
  "https://download.kiwix.org/zim/other/zimgit-food-preparation_en_2025-04.zim"
  "https://download.kiwix.org/zim/other/zimgit-knots_en_2024-08.zim"
  "https://download.kiwix.org/zim/other/zimgit-medicine_en_2024-08.zim"
  "https://download.kiwix.org/zim/wikipedia/wikipedia_en_medicine_nopic_2026-10.zim"
  "https://download.kiwix.org/zim/other/appropedia_en_all_maxi_2026-02.zim"
  "https://download.kiwix.org/zim/other/energypedia_en_all_nopic_2026-06.zim"
  "https://download.kiwix.org/zim/stack_exchange/engineering.stackexchange.com_en_all_2026-10.zim"
  "https://download.kiwix.org/zim/stack_exchange/outdoors.stackexchange.com_en_all_2026-10.zim"
)

wopr_init_priv
wopr_require_pi
LOGIN_USER="$(wopr_login_user)"
[[ -n "$LOGIN_USER" ]] || die "Could not determine the login user. Set WOPR_USER."
INSTALL_DIR="${KIWIX_DIR:-$(eval echo "~${LOGIN_USER}")/kiwix}"

if ! command -v wget >/dev/null 2>&1; then
  say "Installing wget"
  $SUDO apt-get update
  $SUDO apt-get install -y wget
fi

$SUDO mkdir -p "$INSTALL_DIR"
$SUDO chown "$LOGIN_USER:$LOGIN_USER" "$INSTALL_DIR"
cd "$INSTALL_DIR"

AVAIL_KB="$(df -Pk "$INSTALL_DIR" | awk 'NR==2 {print $4}')"
if (( AVAIL_KB < NEED_KB )); then
  die "Not enough free space for this library. Need about 7 GB free. Available: $(( AVAIL_KB / 1024 / 1024 )) GB."
fi

TOOLS_DIR="kiwix-tools_linux-aarch64-${KIWIX_VERSION}"
if [[ ! -x "${TOOLS_DIR}/kiwix-serve" ]]; then
  say "Downloading Kiwix tools ${KIWIX_VERSION}"
  wget -c -O "kiwix-tools_linux-aarch64-${KIWIX_VERSION}.tar.gz" "$TOOLS_URL"
  tar -xzf "kiwix-tools_linux-aarch64-${KIWIX_VERSION}.tar.gz"
fi

for url in "${ZIMS[@]}"; do
  name="$(basename "$url")"
  echo
  echo "Downloading ${name}..."
  wget -c -O "$name" "$url"
  echo "Checking ${name}..."
  wget -q -O "${name}.sha256" "${url}.sha256"
  sha256sum -c "${name}.sha256"
done

SERVE="${INSTALL_DIR}/${TOOLS_DIR}/kiwix-serve"

if wopr_have_systemd; then
  say "Setting Kiwix to start automatically on boot"
  $SUDO tee /etc/systemd/system/kiwix.service >/dev/null << UNIT
[Unit]
Description=Kiwix offline library
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${LOGIN_USER}
ExecStart=/bin/sh -c '${SERVE} --port=${PORT} ${INSTALL_DIR}/*.zim'
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now kiwix.service
else
  warn "systemd is not running here, so the boot service was not started."
fi

$SUDO chown -R "$LOGIN_USER:$LOGIN_USER" "$INSTALL_DIR"
wopr_allow_ufw "$PORT"
IP="$(wopr_lan_ip)"
echo
echo "Kiwix is running."
echo "On this Pi, open:        http://localhost:${PORT}"
echo "On another device, open: http://${IP}:${PORT}"
