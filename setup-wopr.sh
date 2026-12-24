#!/usr/bin/env bash
# WOPR V2 master installer for Raspberry Pi 5 (64-bit Raspberry Pi OS).
#
# Installs components in dependency order, checks prerequisites, and prints a
# summary of LAN URLs and credential locations. Safe to run again.
#
#   bash setup-wopr.sh
#   bash setup-wopr.sh --all
#   bash setup-wopr.sh --only kiwix,maps,dashboard
#   bash setup-wopr.sh --skip jellyfin,qbittorrent --non-interactive
#   bash setup-wopr.sh --help

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"

ALL_COMPONENTS=(kiwix ai maps jellyfin flash qbittorrent dashboard)

declare -A SCRIPT_FOR=(
  [kiwix]="$ROOT/scripts/install-kiwix.sh"
  [ai]="$ROOT/scripts/install-ai-chat.sh"
  [maps]="$ROOT/scripts/install-offline-maps.sh"
  [jellyfin]="$ROOT/scripts/install-jellyfin.sh"
  [flash]="$ROOT/scripts/install-flash-games.sh"
  [qbittorrent]="$ROOT/scripts/install-qbittorrent.sh"
  [dashboard]="$ROOT/scripts/install-dashboard.sh"
)

declare -A LABEL_FOR=(
  [kiwix]="Kiwix offline library (8080)"
  [ai]="AI Chat: Ollama (11434) + Open WebUI (3000)"
  [maps]="Offline maps with search and terrain (8081)"
  [jellyfin]="Jellyfin media server (8096)"
  [flash]="Flash games and chess (8097)"
  [qbittorrent]="qBittorrent web UI (8082)"
  [dashboard]="WOPR dashboard (8088)"
)

declare -A PORT_FOR=(
  [kiwix]="8080"
  [ai]="3000 11434"
  [maps]="8081"
  [jellyfin]="8096"
  [flash]="8097"
  [qbittorrent]="8082"
  [dashboard]="8088"
)

usage() {
  cat <<'EOF'
WOPR V2 installer

Usage:
  bash setup-wopr.sh [options]

Options:
  --all                 Install every component (default for --non-interactive)
  --only LIST           Comma-separated components to install
  --skip LIST           Comma-separated components to skip
  --non-interactive     Do not prompt; use --all unless --only/--skip is given
  --help                Show this help

Components:
  kiwix, ai, maps, jellyfin, flash, qbittorrent, dashboard

Aliases:
  ai-chat=ai  offline-maps=maps  flash-games=flash  pi-dashboard=dashboard

Environment:
  WOPR_USER             Login user to own services and files (default: invoking user)
  WOPR_ALLOW_NON_PI=1   Allow running on a machine that is not aarch64
  WOPR_NONINTERACTIVE=1 Same as --non-interactive
EOF
}

normalize_component() {
  case "$1" in
    kiwix|library) echo kiwix ;;
    ai|ai-chat|ollama|open-webui|openwebui) echo ai ;;
    maps|offline-maps|map) echo maps ;;
    jellyfin|media) echo jellyfin ;;
    flash|flash-games|games|chess) echo flash ;;
    qbittorrent|qbt|torrent) echo qbittorrent ;;
    dashboard|pi-dashboard|home) echo dashboard ;;
    *) return 1 ;;
  esac
}

parse_list() {
  local raw="$1" item norm
  IFS=',' read -r -a items <<< "$raw"
  for item in "${items[@]}"; do
    item="$(echo "$item" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    [[ -n "$item" ]] || continue
    if ! norm="$(normalize_component "$item")"; then
      die "Unknown component '$item'. Use --help for the list."
    fi
    printf '%s\n' "$norm"
  done
}

contains() {
  local needle="$1"; shift
  local x
  for x in "$@"; do
    [[ "$x" == "$needle" ]] && return 0
  done
  return 1
}

NONINTERACTIVE="${WOPR_NONINTERACTIVE:-0}"
WANT_ALL=0
ONLY_RAW=""
SKIP_RAW=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --all) WANT_ALL=1; shift ;;
    --only) ONLY_RAW="${2:-}"; [[ -n "$ONLY_RAW" ]] || die "--only needs a list"; shift 2 ;;
    --skip) SKIP_RAW="${2:-}"; [[ -n "$SKIP_RAW" ]] || die "--skip needs a list"; shift 2 ;;
    --non-interactive) NONINTERACTIVE=1; shift ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

SELECTED=()
if [[ -n "$ONLY_RAW" ]]; then
  mapfile -t SELECTED < <(parse_list "$ONLY_RAW")
elif (( WANT_ALL )) || (( NONINTERACTIVE )) || [[ ! -t 0 ]]; then
  SELECTED=("${ALL_COMPONENTS[@]}")
else
  echo "WOPR V2 installer"
  echo "Select components to install. Press Enter to install all."
  echo
  i=1
  for c in "${ALL_COMPONENTS[@]}"; do
    printf '  %d) %s\n' "$i" "${LABEL_FOR[$c]}"
    i=$((i + 1))
  done
  echo
  read -r -p "Numbers (example: 1,3,7) or Enter for all: " choice || true
  if [[ -z "${choice// }" ]]; then
    SELECTED=("${ALL_COMPONENTS[@]}")
  else
    IFS=',' read -r -a nums <<< "$choice"
    for n in "${nums[@]}"; do
      n="$(echo "$n" | tr -d '[:space:]')"
      [[ "$n" =~ ^[0-9]+$ ]] || die "Not a number: $n"
      idx=$((n - 1))
      (( idx >= 0 && idx < ${#ALL_COMPONENTS[@]} )) || die "Choice out of range: $n"
      SELECTED+=("${ALL_COMPONENTS[$idx]}")
    done
  fi
fi

if [[ -n "$SKIP_RAW" ]]; then
  mapfile -t SKIP_LIST < <(parse_list "$SKIP_RAW")
  FILTERED=()
  for c in "${SELECTED[@]}"; do
    contains "$c" "${SKIP_LIST[@]}" || FILTERED+=("$c")
  done
  SELECTED=("${FILTERED[@]}")
fi

# Keep a stable install order even if --only listed them differently.
ORDERED=()
for c in "${ALL_COMPONENTS[@]}"; do
  contains "$c" "${SELECTED[@]}" && ORDERED+=("$c")
done
SELECTED=("${ORDERED[@]}")
(( ${#SELECTED[@]} > 0 )) || die "No components selected."

echo "WOPR V2 prerequisite checks"
wopr_require_pi
if [[ -d /etc/apt ]]; then
  echo "  OS packages: apt is available"
else
  warn "apt was not found. Some components need Raspberry Pi OS / Debian."
fi
if [[ "$(id -u)" -eq 0 ]] || command -v sudo >/dev/null 2>&1; then
  echo "  Privileges: root or sudo is available"
else
  die "Please run as root or install sudo."
fi

LOGIN_USER="$(wopr_login_user)"
echo "  Login user: ${LOGIN_USER:-unknown}"
echo "  LAN IP:     $(wopr_lan_ip)"

FREE_KB="$(df -Pk / | awk 'NR==2 {print $4}')"
echo "  Free space: $(( FREE_KB / 1024 / 1024 )) GB on /"

echo "  Port check:"
for c in "${SELECTED[@]}"; do
  for p in ${PORT_FOR[$c]}; do
    if wopr_port_busy "$p"; then
      echo "    $p in use (ok if this is a re-run of ${LABEL_FOR[$c]})"
    else
      echo "    $p free for ${LABEL_FOR[$c]}"
    fi
  done
done

echo
echo "Will install:"
for c in "${SELECTED[@]}"; do
  echo "  - ${LABEL_FOR[$c]}"
done

if (( ! NONINTERACTIVE )) && [[ -t 0 ]]; then
  read -r -p "Continue? [Y/n] " yn || true
  case "${yn:-Y}" in
    n|N|no|NO) echo "Cancelled."; exit 0 ;;
  esac
fi

export WOPR_NONINTERACTIVE="$NONINTERACTIVE"
FAILED=()
for c in "${SELECTED[@]}"; do
  script="${SCRIPT_FOR[$c]}"
  [[ -x "$script" || -f "$script" ]] || die "Missing installer: $script"
  say "Installing ${LABEL_FOR[$c]}"
  if bash "$script"; then
    echo "Finished ${LABEL_FOR[$c]}"
  else
    warn "${LABEL_FOR[$c]} failed."
    FAILED+=("$c")
  fi
done

IP="$(wopr_lan_ip)"
echo
echo "==================================================================="
echo " WOPR V2 summary"
echo "==================================================================="
echo " LAN IP: $IP"
echo
for c in "${ALL_COMPONENTS[@]}"; do
  if contains "$c" "${SELECTED[@]}"; then
    if contains "$c" "${FAILED[@]+"${FAILED[@]}"}"; then
      echo " [failed]  ${LABEL_FOR[$c]}"
    else
      echo " [ok]      ${LABEL_FOR[$c]}"
    fi
  else
    echo " [skipped] ${LABEL_FOR[$c]}"
  fi
done
echo
echo " Open from any device on this network:"
contains dashboard "${SELECTED[@]}" && echo "   Dashboard:     http://${IP}:8088"
contains kiwix "${SELECTED[@]}" && echo "   Kiwix:         http://${IP}:8080"
contains maps "${SELECTED[@]}" && echo "   Offline maps:  http://${IP}:8081"
contains qbittorrent "${SELECTED[@]}" && echo "   qBittorrent:   http://${IP}:8082"
contains ai "${SELECTED[@]}" && echo "   AI Chat:       http://${IP}:3000"
contains jellyfin "${SELECTED[@]}" && echo "   Jellyfin:      http://${IP}:8096"
contains flash "${SELECTED[@]}" && echo "   Flash/Chess:   http://${IP}:8097"
echo
echo " Credential locations (never committed to git):"
contains qbittorrent "${SELECTED[@]}" && echo "   qBittorrent web login: /root/qbittorrent-login.txt"
contains ai "${SELECTED[@]}" && echo "   Open WebUI secret:     ~${LOGIN_USER}/wopr-ai/open-webui-secret"
contains jellyfin "${SELECTED[@]}" && echo "   Samba share password:  set with  sudo smbpasswd -a ${LOGIN_USER}"
echo
if (( ${#FAILED[@]} > 0 )); then
  echo " Some components failed: ${FAILED[*]}"
  exit 1
fi
echo " Done. Re-running this installer updates apps and keeps saved settings."
echo "==================================================================="
