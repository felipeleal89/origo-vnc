#!/usr/bin/env bash
#
# origo-vnc-reset.sh
# ------------------
# Surgical RealVNC reset + resilience layer for the "Origo" headless workstation
# (PWS-PRISMA / Prodeccad). It removes ONLY the expired RealVNC cloud-pairing and
# licence residue, reinstalls VNC Server cleanly, lays down an out-of-band rescue
# layer (SSH, Tailscale, x11vnc, ipmitool, Timeshift), sets a DIRECT connection
# password independent of the cloud, and pins the NVIDIA driver + kernel.
#
# The software-EDID display stack is SACRED:
#   /etc/X11/xorg.conf        (ConnectedMonitor, CustomEDID, ModeValidation)
#   /etc/X11/edid-nvidia.bin  (injected EDID blob)
# These are backed up BEFORE teardown and restored if they ever disappear.
# This script NEVER edits the NVIDIA driver or kernel beyond `apt-mark hold`.
# No secrets or licence keys live in this file: licence is interactive only.
#
# Idempotent: safe to re-run. Every stop/disable/remove tolerates "already gone".
#
# Version: 0.1.0
#
set -euo pipefail

# --- Constants -------------------------------------------------------------
SCRIPT_VERSION="0.1.0"
VNC_VERSION="7.17.0"
DEB_URL="https://downloads.realvnc.com/download/file/vnc.files/VNC-Server-7.17.0-Linux-x64.deb"
DEB_NAME="VNC-Server-${VNC_VERSION}-Linux-x64.deb"

XORG_CONF="/etc/X11/xorg.conf"
EDID_BIN="/etc/X11/edid-nvidia.bin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/root/origo-backups/${STAMP}"
RESILIENCE_PKGS=(openssh-server x11vnc ipmitool timeshift curl ca-certificates)

# --- Logging helpers -------------------------------------------------------
log()   { printf '\033[1;32m[origo]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[origo][WARN]\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m[origo][FATAL]\033[0m %s\n' "$*" >&2; exit 1; }
phase() { printf '\n\033[1;36m=== PHASE %s ===\033[0m\n' "$*"; }

# Restore the sacred display stack from this run's backup if either file vanished.
restore_display_stack() {
  local restored=0
  if [ ! -f "$XORG_CONF" ] && [ -f "${BACKUP_DIR}/xorg.conf" ]; then
    cp -a "${BACKUP_DIR}/xorg.conf" "$XORG_CONF"
    restored=1
    warn "xorg.conf was missing — restored from backup."
  fi
  if [ ! -f "$EDID_BIN" ] && [ -f "${BACKUP_DIR}/edid-nvidia.bin" ]; then
    cp -a "${BACKUP_DIR}/edid-nvidia.bin" "$EDID_BIN"
    restored=1
    warn "edid-nvidia.bin was missing — restored from backup."
  fi
  if [ "$restored" -eq 1 ]; then
    log "Display stack integrity restored."
  fi
  return 0
}

# ===========================================================================
phase "0 — Preflight"
# ===========================================================================
[ "$(id -u)" -eq 0 ] || die "Run as root (sudo ./origo-vnc-reset.sh)."
command -v apt-get >/dev/null 2>&1 || die "apt-get not found — this expects Ubuntu."
log "origo-vnc-reset v${SCRIPT_VERSION} — target VNC ${VNC_VERSION}"

mkdir -p "$BACKUP_DIR"
log "Backup dir: ${BACKUP_DIR}"

# Back up the sacred display stack BEFORE anything else touches the system.
if [ -f "$XORG_CONF" ]; then
  cp -a "$XORG_CONF" "${BACKUP_DIR}/xorg.conf"
  log "Backed up ${XORG_CONF}"
else
  warn "${XORG_CONF} not present at preflight — cannot back it up. Continuing."
fi
if [ -f "$EDID_BIN" ]; then
  cp -a "$EDID_BIN" "${BACKUP_DIR}/edid-nvidia.bin"
  log "Backed up ${EDID_BIN}"
else
  warn "${EDID_BIN} not present at preflight — cannot back it up. Continuing."
fi

# Opportunistic Timeshift snapshot if Timeshift is already installed.
if command -v timeshift >/dev/null 2>&1; then
  timeshift --create --comments "pre origo-vnc-reset ${STAMP}" --scripted \
    || warn "Timeshift snapshot failed (continuing)."
fi

# ===========================================================================
phase "1 — Locate the VNC .deb"
# ===========================================================================
DEB_PATH=""
for cand in "${SCRIPT_DIR}/${DEB_NAME}" "/root/${DEB_NAME}" "/tmp/origo/${DEB_NAME}"; do
  if [ -f "$cand" ]; then DEB_PATH="$cand"; break; fi
done

if [ -z "$DEB_PATH" ]; then
  log "No local ${DEB_NAME} found — downloading."
  DL_DIR="${SCRIPT_DIR}"
  [ -w "$DL_DIR" ] || DL_DIR="/tmp/origo"
  mkdir -p "$DL_DIR"
  DEB_PATH="${DL_DIR}/${DEB_NAME}"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 -o "$DEB_PATH" "$DEB_URL"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$DEB_PATH" "$DEB_URL"
  else
    die "Neither curl nor wget available to fetch ${DEB_URL}"
  fi
fi
[ -s "$DEB_PATH" ] || die "VNC .deb is missing or empty: ${DEB_PATH}"
log "Using package: ${DEB_PATH}"

# ===========================================================================
phase "2 — Surgical teardown (RealVNC residue ONLY)"
# ===========================================================================
# Stop & disable both possible RealVNC service-mode units. Never fail on absence.
for unit in vncserver-x11-serviced vncserver-virtuald; do
  systemctl stop "$unit"    2>/dev/null || true
  systemctl disable "$unit" 2>/dev/null || true
done
# Kill any stray daemons still holding the display.
pkill -f vncserver-x11 2>/dev/null || true

# Remove the package so phase 3 can reinstall cleanly (config residue handled below).
apt-get -y remove realvnc-vnc-server 2>/dev/null || true

# Remove ONLY the cloud-pairing identity + expired-licence residue.
# These dirs hold the broken cloud pairing and the expired licence — nothing else.
rm -rf /root/.vnc 2>/dev/null || true
rm -rf /etc/vnc   2>/dev/null || true

# The display stack is sacred — never removed above, but verify and self-heal.
restore_display_stack
[ -f "$XORG_CONF" ] || warn "xorg.conf absent and no backup to restore — display may not come up!"
[ -f "$EDID_BIN" ]  || warn "edid-nvidia.bin absent and no backup to restore — display may not come up!"
log "Teardown complete. Display stack untouched."

# ===========================================================================
phase "3 — Clean install of VNC Server ${VNC_VERSION}"
# ===========================================================================
dpkg -i "$DEB_PATH" || true          # may report dependency issues...
apt-get -f install -y                 # ...which this resolves.
command -v vncserver-x11 >/dev/null 2>&1 || warn "vncserver-x11 binary not found after install."
log "VNC Server installed."

# ===========================================================================
phase "4 — Resilience dependencies"
# ===========================================================================
export DEBIAN_FRONTEND=noninteractive
apt-get update -y || warn "apt-get update reported errors (continuing)."
apt-get install -y "${RESILIENCE_PKGS[@]}" || warn "Some resilience packages failed to install."

# Tailscale (egress-only mesh) via official installer — idempotent.
if ! command -v tailscale >/dev/null 2>&1; then
  log "Installing Tailscale."
  curl -fsSL https://tailscale.com/install.sh | sh || warn "Tailscale install failed."
else
  log "Tailscale already present."
fi

systemctl enable --now ssh        2>/dev/null \
  || systemctl enable --now sshd 2>/dev/null || true
systemctl enable --now tailscaled 2>/dev/null || true
log "Resilience layer ready (SSH + Tailscale daemon up; x11vnc/ipmitool/timeshift installed)."

# ===========================================================================
phase "5 — Enable service + DIRECT connection password"
# ===========================================================================
systemctl enable --now vncserver-x11-serviced 2>/dev/null \
  || warn "Could not enable vncserver-x11-serviced (check licence/pairing)."

# Ensure direct (VncAuth) password auth is allowed alongside cloud — no cloud dependency.
# Deterministic write: strip any existing Authentication= line, then set the desired one.
# This is idempotent — re-running yields the exact same single line, never a blind append.
mkdir -p /root/.vnc/config.d
CFG="/root/.vnc/config.d/vncserver-x11"
touch "$CFG"
grep -v '^Authentication=' "$CFG" > "${CFG}.tmp" 2>/dev/null || true
printf 'Authentication=SystemAuth,VncAuth\n' >> "${CFG}.tmp"
mv "${CFG}.tmp" "$CFG"

echo
log "Licence check:"
vnclicense -check 2>&1 || warn "vnclicense -check failed (expected if not yet re-licensed)."

echo
log "INTERACTIVE: set the DIRECT VNC password now (independent of the cloud)."
log "Press Ctrl+C to skip if you will do this later."
vncpasswd -service || warn "vncpasswd -service skipped/failed — set it before relying on direct access."

systemctl restart vncserver-x11-serviced 2>/dev/null || true
cat <<'NOTE'

  >> MANUAL pairing step (do this at the console or after direct login):
     Pair Origo to the RealVNC account  f.leal@prodeccad.com  (NOT the personal one).
     Then bring the mesh up:  tailscale up   (note the Tailscale IP shown).

NOTE

# ===========================================================================
phase "6 — Install /usr/local/bin/origo-revive"
# ===========================================================================
cat > /usr/local/bin/origo-revive <<'REVIVE'
#!/usr/bin/env bash
# origo-revive — the "magic word". Brings the headless display + VNC back to life
# without the cloud. Self-heals the sacred display stack from the latest backup.
set -euo pipefail
XORG_CONF="/etc/X11/xorg.conf"; EDID_BIN="/etc/X11/edid-nvidia.bin"
LATEST_BACKUP="$(ls -1d /root/origo-backups/*/ 2>/dev/null | tail -n1 || true)"

say() { printf '\033[1;32m[revive]\033[0m %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo origo-revive"; exit 1; }

# Self-heal sacred files from the most recent backup if missing.
if [ -n "$LATEST_BACKUP" ]; then
  if [ ! -f "$XORG_CONF" ] && cp -a "${LATEST_BACKUP}xorg.conf" "$XORG_CONF" 2>/dev/null; then
    say "restored xorg.conf"
  fi
  if [ ! -f "$EDID_BIN" ] && cp -a "${LATEST_BACKUP}edid-nvidia.bin" "$EDID_BIN" 2>/dev/null; then
    say "restored edid-nvidia.bin"
  fi
fi

say "restarting display manager + VNC service"
systemctl restart gdm 2>/dev/null || systemctl restart display-manager 2>/dev/null || true
systemctl restart vncserver-x11-serviced 2>/dev/null || true

say "ensuring Tailscale mesh is up"
systemctl start tailscaled 2>/dev/null || true
tailscale up 2>/dev/null || true

# Fallback: raw x11vnc on the running :0 if the RealVNC service won't come up.
if ! systemctl is-active --quiet vncserver-x11-serviced; then
  say "RealVNC service down — starting x11vnc fallback on :0 (localhost/Tailscale only)"
  pkill -f 'x11vnc' 2>/dev/null || true
  x11vnc -display :0 -auth guess -localhost -forever -bg 2>/dev/null \
    || say "x11vnc fallback failed — connect via SSH and inspect Xorg logs."
fi

say "tailscale IP: $(tailscale ip -4 2>/dev/null || echo 'n/a')"
say "done."
REVIVE
chmod +x /usr/local/bin/origo-revive
log "Installed /usr/local/bin/origo-revive"

# ===========================================================================
phase "7 — Pin NVIDIA driver + kernel"
# ===========================================================================
mapfile -t NV_PKGS < <(dpkg-query -W -f='${Package}\n' 'nvidia*' 'libnvidia*' 2>/dev/null | sort -u || true)
if [ "${#NV_PKGS[@]}" -gt 0 ]; then
  apt-mark hold "${NV_PKGS[@]}" 2>/dev/null || true
  log "Held NVIDIA packages: ${NV_PKGS[*]}"
else
  warn "No nvidia* packages found to hold."
fi
apt-mark hold "linux-image-$(uname -r)" "linux-headers-$(uname -r)" \
              linux-image-generic linux-headers-generic 2>/dev/null || true
log "Held running kernel + generic kernel meta-packages."

# ===========================================================================
phase "8 — Verify"
# ===========================================================================
restore_display_stack
if [ -f "$XORG_CONF" ]; then echo "  xorg.conf present:        yes"; else echo "  xorg.conf present:        NO"; fi
if [ -f "$EDID_BIN" ];  then echo "  edid-nvidia.bin present:  yes"; else echo "  edid-nvidia.bin present:  NO"; fi
echo "  vncserver-x11-serviced:   $(systemctl is-active vncserver-x11-serviced 2>/dev/null || echo inactive)"
echo "  ssh:                      $(systemctl is-active ssh 2>/dev/null || systemctl is-active sshd 2>/dev/null || echo inactive)"
echo "  tailscaled:               $(systemctl is-active tailscaled 2>/dev/null || echo inactive)"
echo "  tailscale IP:             $(tailscale ip -4 2>/dev/null || echo 'not up yet')"
if [ -x /usr/local/bin/origo-revive ]; then echo "  origo-revive:             installed"; else echo "  origo-revive:             MISSING"; fi
echo "  held packages:"
apt-mark showhold 2>/dev/null | sed 's/^/    /' || true
if command -v nvidia-smi >/dev/null 2>&1; then
  echo "  GPU clients (Xorg/gnome-shell should appear):"
  nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader 2>/dev/null | sed 's/^/    /' || true
fi
if command -v glxinfo >/dev/null 2>&1; then
  DISPLAY=:0 glxinfo -B 2>/dev/null | grep -i "OpenGL renderer" | sed 's/^/  /' \
    || echo "  (glxinfo ran but no renderer line matched — display may not be up yet)"
else
  echo "  (glxinfo not installed — apt install mesa-utils)"
fi

echo
log "DONE. Rescue phrase: ssh via Tailscale, then 'sudo origo-revive'."
log "Backup of sacred display stack kept at: ${BACKUP_DIR}"
