# Shared helpers for WOPR V2 installers.
# shellcheck shell=bash

wopr_script_dir() {
  local src="${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}"
  cd "$(dirname "$src")" && pwd
}

wopr_repo_root() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  printf '%s\n' "$here"
}

say()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

wopr_init_priv() {
  if [[ "$(id -u)" -eq 0 ]]; then
    SUDO=""
  else
    command -v sudo >/dev/null 2>&1 || die "Please run this as root or install sudo."
    SUDO="sudo"
  fi
}

wopr_login_user() {
  local user="${WOPR_USER:-${SUDO_USER:-${USER:-}}}"
  if [[ -z "$user" || "$user" == "root" ]]; then
    user="$(logname 2>/dev/null || true)"
  fi
  if [[ -z "$user" || "$user" == "root" ]]; then
    user="$(awk -F: '$3 >= 1000 && $3 < 65534 { print $1; exit }' /etc/passwd)"
  fi
  printf '%s\n' "$user"
}

wopr_lan_ip() {
  local ip=""
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
  if [[ -z "$ip" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  printf '%s\n' "${ip:-<pi-ip>}"
}

wopr_require_pi() {
  local arch
  arch="$(uname -m)"
  if [[ "$arch" != "aarch64" && "$arch" != "arm64" ]]; then
    if [[ "${WOPR_ALLOW_NON_PI:-0}" == "1" ]]; then
      warn "This installer is meant for 64-bit Raspberry Pi OS, but this machine reports '$arch'. Continuing because WOPR_ALLOW_NON_PI=1."
    else
      die "This installer is for the 64-bit Raspberry Pi 5 (aarch64). This machine reports '$arch'. Set WOPR_ALLOW_NON_PI=1 to override."
    fi
  fi
}

wopr_require_apt() {
  [[ -f /etc/os-release && -d /etc/apt ]] || die "This installer needs Raspberry Pi OS / Debian with apt."
}

wopr_port_busy() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -ltnH "sport = :${port}" 2>/dev/null | grep -q .
  else
    python3 - "$port" <<'PY'
import socket, sys
s = socket.socket(); s.settimeout(1)
busy = s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0
sys.exit(0 if busy else 1)
PY
  fi
}

wopr_port_cmdline_has() {
  local port="$1" needle="$2" pid cmd
  command -v ss >/dev/null 2>&1 || return 1
  for pid in $($SUDO ss -ltnpH "sport = :${port}" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    if [[ "$cmd" == *"$needle"* ]]; then
      return 0
    fi
  done
  return 1
}

wopr_allow_ufw() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
    say "Firewall (ufw) is active: allowing port $port"
    $SUDO ufw allow "${port}/tcp" >/dev/null || warn "Could not add the ufw rule for port $port."
  fi
}

wopr_need_kb() {
  local path="$1" need_kb="$2" avail_kb
  avail_kb="$(df -Pk "$path" | awk 'NR==2 {print $4}')"
  if (( avail_kb < need_kb )); then
    die "Not enough free space. Need about $(( need_kb / 1024 / 1024 + 1 )) GB free. Available: $(( avail_kb / 1024 / 1024 )) GB."
  fi
}

wopr_have_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

export WOPR_RESERVED_PORTS=" 3000 8080 8081 8082 8088 8096 8097 11434 "
