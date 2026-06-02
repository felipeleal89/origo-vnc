#!/usr/bin/env bash
#
# release.sh
# ----------
# Repeatable ritual: stamp the current origo-vnc-reset.sh as a versioned release
# onto a USB stick under ORIGO-RELEASES/vX.Y.Z/, alongside CHANGELOG, a generated
# README and SHA256SUMS, then verify by reading the files back FROM the stick.
#
# Safe + idempotent: re-running for the same version re-validates, never duplicates.
# NEVER formats, NEVER deletes anything outside ORIGO-RELEASES/, NEVER auto-unmounts.
#
set -euo pipefail

log()  { printf '\033[1;32m[release]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[release][WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[release][FATAL]\033[0m %s\n' "$*" >&2; exit 1; }

REAL_USER="${SUDO_USER:-$USER}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_SCRIPT="${SCRIPT_DIR}/origo-vnc-reset.sh"
SRC_CHANGELOG="${SCRIPT_DIR}/CHANGELOG.md"

[ -f "$SRC_SCRIPT" ]    || die "origo-vnc-reset.sh not found next to release.sh"
[ -f "$SRC_CHANGELOG" ] || die "CHANGELOG.md not found next to release.sh"

# --- Read version from the script header -----------------------------------
VERSION="$(grep -m1 '^# Version:' "$SRC_SCRIPT" | awk '{print $3}')"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  die "Could not parse semver from '# Version:' line (got '${VERSION}')."
fi
log "Release version: v${VERSION}"

# --- Detect the USB stick ---------------------------------------------------
candidates=()
for base in "/media/${REAL_USER}" "/run/media/${REAL_USER}"; do
  [ -d "$base" ] || continue
  for m in "$base"/*; do
    [ -d "$m" ] && candidates+=("$m")
  done
done

case "${#candidates[@]}" in
  0)
    die "No mounted media found under /media/${REAL_USER} or /run/media/${REAL_USER}."
    ;;
  1)
    USB="${candidates[0]}"
    log "Detected stick: ${USB}"
    ;;
  *)
    echo "Multiple mounted volumes found — choose the target:"
    select choice in "${candidates[@]}"; do
      if [ -n "${choice:-}" ]; then USB="$choice"; break; fi
      echo "Invalid selection."
    done
    ;;
esac
[ -w "$USB" ] || die "Target ${USB} is not writable."

# --- Detect filesystem -> decide 'latest' strategy --------------------------
# vfat/exfat/msdos cannot hold POSIX symlinks: 'latest' must be a real copy there.
# ext4 and friends can: 'latest' may be a symlink.
FSTYPE="$(findmnt -n -o FSTYPE --target "$USB" 2>/dev/null || true)"
[ -n "$FSTYPE" ] || FSTYPE="$(lsblk -no FSTYPE "$(findmnt -n -o SOURCE --target "$USB" 2>/dev/null)" 2>/dev/null | head -n1 || true)"
[ -n "$FSTYPE" ] || FSTYPE="unknown"
log "Filesystem detected: ${FSTYPE}"

case "$FSTYPE" in
  vfat|exfat|msdos|fat|fat32) LATEST_MODE="copy" ;;
  *)                          LATEST_MODE="symlink" ;;
esac
log "'latest' strategy: ${LATEST_MODE}"

# --- Build the release tree -------------------------------------------------
REL_ROOT="${USB}/ORIGO-RELEASES"
VDIR="${REL_ROOT}/v${VERSION}"
mkdir -p "$VDIR"

cp -f "$SRC_SCRIPT"    "${VDIR}/origo-vnc-reset.sh"
cp -f "$SRC_CHANGELOG" "${VDIR}/CHANGELOG.md"
chmod +x "${VDIR}/origo-vnc-reset.sh"

# --- Generate README.md -----------------------------------------------------
cat > "${VDIR}/README.md" <<README
# Origo — Release v${VERSION}

## (a) Spec resumida da Origo
- Custódia: Prodeccad — máquina do cliente, fisicamente nas instalações da PWS.
- CPU: AMD Threadripper PRO 7995WX | GPU: NVIDIA RTX PRO 6000 Blackwell
- OS: Ubuntu HEADLESS (sem monitor). Acesso remoto: RealVNC Server em service mode.
- Display headless via EDID por SOFTWARE (ARQUIVOS SAGRADOS — nunca apagar):
    /etc/X11/xorg.conf        (ConnectedMonitor, CustomEDID, ModeValidation)
    /etc/X11/edid-nvidia.bin  (EDID injetado)
  O script faz backup destes antes do teardown e restaura se sumirem.
- BMC: ASPEED (prov. AST2600). Saída onboard aparece "connected" (card1-DP-1);
  saídas da RTX aparecem "disconnected" — esperado (o display vem do EDID de software).
- Dongle dummy plug: REDUNDANTE (está na porta do ASPEED, não na GPU).
- VNC alvo: 7.17.0. Conta de pareamento correta: f.leal@prodeccad.com.

## (b) Sequência EXATA de execução presencial na PWS
1. Plugar um monitor na saída de vídeo ONBOARD do BMC ASPEED (NÃO na RTX).
2. Console local: Ctrl+Alt+F3.
3. Checar rede:
     ip -brief a
     ip route
     ping -c3 8.8.8.8        # conectividade IP crua
     ping -c3 google.com     # DNS
4. Checar licença RealVNC:
     vnclicense -check
5. Rodar o reset:
     sudo ./origo-vnc-reset.sh
6. Completar os passos INTERATIVOS (o script pausa):
     - vncpasswd -service                 # senha de conexão DIRETA (independe da cloud)
     - parear na conta f.leal@prodeccad.com
     - tailscale up                       # ANOTAR o IP Tailscale exibido
7. Frase de resgate ("magic word"), a partir de qualquer lugar:
     ssh <usuario>@<IP-Tailscale>         # SSH via Tailscale
     sudo origo-revive                    # revive display + VNC + fallback x11vnc

## (c) Lembrete final
- Snapshot Timeshift + apt-mark hold (NVIDIA + kernel) já aplicados pelo script.
- NÃO expor porta inbound no firewall do PWS — Tailscale é apenas saída (egress).
README

# --- Checksums + read-back verification -------------------------------------
( cd "$VDIR" && sha256sum origo-vnc-reset.sh CHANGELOG.md README.md > SHA256SUMS )
log "Generated SHA256SUMS."

log "Flushing to disk before verification..."
sync
# CRITICAL: re-read the files FROM the stick and confirm the hashes. Never declare
# success on an unverified write.
if ! ( cd "$VDIR" && sha256sum -c SHA256SUMS ); then
  die "Read-back verification FAILED — do NOT trust this release."
fi
log "Read-back verification OK."

# --- 'latest' pointer -------------------------------------------------------
if [ "$LATEST_MODE" = "symlink" ]; then
  ln -sfn "v${VERSION}" "${REL_ROOT}/latest"
  log "Updated 'latest' -> v${VERSION} (symlink)."
else
  rm -rf "${REL_ROOT}/latest"
  cp -a "$VDIR" "${REL_ROOT}/latest"
  log "Updated 'latest' (copy of v${VERSION}; FS ${FSTYPE} cannot hold symlinks)."
fi

sync

# --- Summary ----------------------------------------------------------------
SCRIPT_HASH="$(sha256sum "${VDIR}/origo-vnc-reset.sh" | awk '{print $1}')"
echo
log "================= RELEASE COMPLETE ================="
log " Version written : v${VERSION}"
log " Path on stick   : ${VDIR}"
log " Script SHA256   : ${SCRIPT_HASH}"
log " Filesystem      : ${FSTYPE} (latest = ${LATEST_MODE})"
log " latest -> v${VERSION}"
log "==================================================="
warn "Data is flushed (sync done). It is now safe to remove the stick."
warn "This script did NOT unmount it — eject manually when ready."
