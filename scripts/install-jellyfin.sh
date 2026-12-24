#!/usr/bin/env bash
# Install Jellyfin media server on a Raspberry Pi 5.
# Optional Samba share of /srv/jellyfin. Set JELLYFIN_SAMBA=0 to skip Samba.
#
# Safe to run again. Existing media files are never deleted.
#
# Run:  bash scripts/install-jellyfin.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

JF_PORT="${JELLYFIN_PORT:-8096}"
MEDIA_ROOT=/srv/jellyfin
SHARE_NAME=jellyfin
KEY_URL="https://repo.jellyfin.org/jellyfin_team.gpg.key"
KEYRING=/etc/apt/keyrings/jellyfin.gpg
SOURCES=/etc/apt/sources.list.d/jellyfin.sources
SMB_DROPIN=/etc/samba/smb.conf.d/jellyfin.conf
ENABLE_SAMBA="${JELLYFIN_SAMBA:-1}"

wopr_require_pi
wopr_require_apt

# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
CODENAME="${VERSION_CODENAME:-}"
if [[ -n "${DEBIAN_CODENAME:-}" ]]; then CODENAME="$DEBIAN_CODENAME"; fi

case "$OS_ID" in
  debian|raspbian) ;;
  *) die "Unsupported OS '$OS_ID'. This script is for 64-bit Raspberry Pi OS (Debian)." ;;
esac

SUITE="$CODENAME"
case "$CODENAME" in
  trixie|bookworm) ;;
  *)
    warn "OS codename '$CODENAME' is not one Jellyfin lists for Debian; using the 'trixie' repository."
    SUITE="trixie"
    ;;
esac

if [[ $(id -u) -ne 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is required."
  exec sudo -E bash "$0" "$@"
fi
LOGIN_USER="$(wopr_login_user)"
[[ -n "$LOGIN_USER" ]] || die "Could not determine your login user. Run with: sudo bash scripts/install-jellyfin.sh"

DPKG_ARCH="$(dpkg --print-architecture)"
[[ "$DPKG_ARCH" == "arm64" || "${WOPR_ALLOW_NON_PI:-0}" == "1" ]] || die "Expected arm64 packages, but dpkg architecture is '$DPKG_ARCH'."

echo "Jellyfin installer for Raspberry Pi 5"
echo "  OS:          ${PRETTY_NAME:-$OS_ID} (suite: $SUITE)"
echo "  Login user:  $LOGIN_USER"
echo "  Media folder: $MEDIA_ROOT"

FREE_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
if (( FREE_MB < 2048 )); then
  warn "Only ${FREE_MB} MB free on /. Jellyfin itself needs well under 1 GB, but movies need much more."
fi

port_owner() {
  ss -ltnpH "sport = :$1" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -1
}
if ss -ltnH "sport = :$JF_PORT" 2>/dev/null | grep -q .; then
  OWNER="$(port_owner "$JF_PORT" || true)"
  if [[ "$OWNER" == *jellyfin* ]] || systemctl is-active --quiet jellyfin 2>/dev/null; then
    echo "  Port $JF_PORT: already used by Jellyfin (fine, reinstalling/updating)."
  else
    warn "Port $JF_PORT is already used by another program (${OWNER:-unknown}). Jellyfin may not start. Nothing was stopped."
  fi
fi

export DEBIAN_FRONTEND=noninteractive

say "Installing helper packages"
apt-get update -qq || warn "apt-get update reported a problem; continuing."
if [[ "$ENABLE_SAMBA" == "1" ]]; then
  apt-get install -y -qq curl gnupg ca-certificates samba acl >/dev/null
else
  apt-get install -y -qq curl gnupg ca-certificates acl >/dev/null
fi

say "Adding the official Jellyfin repository (suite: $SUITE, arm64)"
install -d -m 0755 /etc/apt/keyrings
TMP_KEY="$(mktemp)"
curl -fsSL "$KEY_URL" -o "$TMP_KEY" || die "Could not download the Jellyfin signing key from $KEY_URL"
if grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$TMP_KEY"; then
  gpg --dearmor --yes -o "$KEYRING" "$TMP_KEY"
else
  install -m 0644 "$TMP_KEY" "$KEYRING"
fi
rm -f "$TMP_KEY"
chmod 0644 "$KEYRING"

rm -f /etc/apt/sources.list.d/jellyfin.list

cat > "$SOURCES" <<EOF
Types: deb
URIs: https://repo.jellyfin.org/debian
Suites: $SUITE
Components: main
Architectures: arm64
Signed-By: $KEYRING
EOF

apt-get update -qq || die "apt-get update failed after adding the Jellyfin repository. Check the internet connection."

say "Installing Jellyfin (this can take a few minutes)"
apt-get install -y jellyfin

say "Enabling Jellyfin so it starts now and after every reboot"
systemctl daemon-reload
systemctl enable jellyfin >/dev/null 2>&1 || true
systemctl start jellyfin || warn "Jellyfin did not start. See: journalctl -u jellyfin -n 50 --no-pager"

say "Creating media folders in $MEDIA_ROOT"
getent group jellyfin >/dev/null || groupadd --system jellyfin

install -d -m 2775 -o "$LOGIN_USER" -g jellyfin "$MEDIA_ROOT"
for d in movies photos; do
  install -d -m 2775 -o "$LOGIN_USER" -g jellyfin "$MEDIA_ROOT/$d"
done

chgrp -R jellyfin "$MEDIA_ROOT"
chmod -R g+rwX "$MEDIA_ROOT"
find "$MEDIA_ROOT" -type d -exec chmod g+s {} +

usermod -aG jellyfin "$LOGIN_USER"

SMB_PW_SET=no
if [[ "$ENABLE_SAMBA" == "1" ]]; then
  say "Setting up the Samba share \\\\$(hostname)\\$SHARE_NAME -> $MEDIA_ROOT"
  install -d -m 0755 /etc/samba/smb.conf.d
  if ! grep -Eq '^[[:space:]]*include[[:space:]]*=[[:space:]]*/etc/samba/smb\.conf\.d/' /etc/samba/smb.conf; then
    [[ -f /etc/samba/smb.conf.pre-jellyfin ]] || cp -a /etc/samba/smb.conf /etc/samba/smb.conf.pre-jellyfin
    printf '\n# Added by install-jellyfin.sh\ninclude = /etc/samba/smb.conf.d/jellyfin.conf\n' >> /etc/samba/smb.conf
  fi

  cat > "$SMB_DROPIN" <<EOF
# Added by install-jellyfin.sh - share for copying movies/photos to Jellyfin
[$SHARE_NAME]
   comment = Jellyfin media
   path = $MEDIA_ROOT
   browseable = yes
   read only = no
   valid users = $LOGIN_USER
   force group = jellyfin
   create mask = 0664
   force create mode = 0660
   directory mask = 2775
   force directory mode = 2770
EOF

  if testparm -s >/dev/null 2>&1; then
    systemctl enable smbd >/dev/null 2>&1 || true
    systemctl restart smbd || warn "Samba did not restart. See: journalctl -u smbd -n 50 --no-pager"
    systemctl enable nmbd >/dev/null 2>&1 || true
    systemctl restart nmbd >/dev/null 2>&1 || true
  else
    warn "Samba configuration test failed (testparm). The share was not enabled."
    testparm -s 2>&1 | tail -5 || true
  fi

  if pdbedit -L 2>/dev/null | cut -d: -f1 | grep -qx "$LOGIN_USER"; then
    SMB_PW_SET=yes
  fi

  HAVE_TTY=no
  if { : < /dev/tty; } 2>/dev/null; then HAVE_TTY=yes; fi

  if [[ "$SMB_PW_SET" == "no" && "$HAVE_TTY" == "yes" && "${WOPR_NONINTERACTIVE:-0}" != "1" ]]; then
    echo
    echo "Choose a password for the Windows network share (user name: $LOGIN_USER)."
    echo "It can be different from your Pi login password. You will type it twice."
    if smbpasswd -a "$LOGIN_USER" < /dev/tty; then
      smbpasswd -e "$LOGIN_USER" >/dev/null 2>&1 || true
      SMB_PW_SET=yes
    else
      warn "Samba password was not set."
    fi
  fi
else
  echo "Samba share skipped (JELLYFIN_SAMBA=0)."
fi

say "Looking for external drives (read-only check; nothing is formatted or remounted)"
FOUND_EXT=no
while read -r target source fstype; do
  [[ -n "$target" ]] || continue
  case "$target" in
    /media|/mnt|/media/*|/mnt/*)
      echo "  $target  (device $source, format $fstype, $(df -Ph "$target" 2>/dev/null | awk 'NR==2 {print $4" free"}'))"
      FOUND_EXT=yes
      ;;
  esac
done < <(findmnt -rn -o TARGET,SOURCE,FSTYPE 2>/dev/null)
if [[ "$FOUND_EXT" == "no" ]]; then
  echo "  No external drives mounted under /media or /mnt."
fi

say "Waiting for Jellyfin to answer on port $JF_PORT"
OK=no
for _ in $(seq 1 30); do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$JF_PORT/health" 2>/dev/null || true)"
  if [[ "$CODE" == "200" ]]; then OK=yes; break; fi
  if [[ "$CODE" == "503" ]]; then OK=loading; fi
  sleep 2
done

PI_IP="$(wopr_lan_ip)"
HOSTN="$(hostname)"

echo
echo "==================================================================="
if [[ "$OK" == "loading" ]]; then
  echo " Jellyfin is running and still starting up (first start can take a minute)."
  echo " Installed version: $(dpkg-query -W -f='${Version}' jellyfin 2>/dev/null)"
elif [[ "$OK" == "yes" ]]; then
  echo " Jellyfin is running.  Installed version: $(dpkg-query -W -f='${Version}' jellyfin 2>/dev/null)"
else
  echo " Jellyfin is installed but did not answer yet."
  echo " Check with:  sudo systemctl status jellyfin --no-pager"
fi
echo " Starts automatically after reboot: $(systemctl is-enabled jellyfin 2>/dev/null || echo unknown)"
echo
echo " Open Jellyfin:   http://$PI_IP:$JF_PORT"
echo "            or:   http://$HOSTN.local:$JF_PORT"
echo
echo " Media folders:   $MEDIA_ROOT/movies"
echo "                  $MEDIA_ROOT/photos"
echo
if [[ "$ENABLE_SAMBA" == "1" ]]; then
  printf ' Windows share:   \\\\%s\\%s    (or \\\\%s\\%s)\n' "$PI_IP" "$SHARE_NAME" "$HOSTN" "$SHARE_NAME"
  echo " Share user name: $LOGIN_USER"
  if [[ "$SMB_PW_SET" == "yes" ]]; then
    echo " Share password:  set"
  else
    echo " Share password:  NOT set yet. Run:  sudo smbpasswd -a $LOGIN_USER"
  fi
fi
echo
echo " In the Jellyfin setup wizard, add a library with folder $MEDIA_ROOT/movies"
echo " (content type Movies) and optionally $MEDIA_ROOT/photos (content type Photos)."
echo "==================================================================="
