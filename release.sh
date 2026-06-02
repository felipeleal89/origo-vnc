#!/usr/bin/env bash
#
# release.sh
# ----------
# Repeatable ritual: stamp the current origo-vnc-reset.sh as a versioned release
# onto a USB stick under ORIGO-RELEASES/vX.Y.Z/, alongside CHANGELOG, a generated
# README and SHA256SUMS, then verify by reading the files back FROM the stick.
#
# Cross-platform: runs on macOS (Darwin) and Linux. The release can be CREATED on
# either, but the stick is USED on the Linux Origo (Ubuntu).
#
# Safe + idempotent: re-running for the same version re-validates, never duplicates.
# Does NOT require root, NEVER formats, NEVER deletes anything outside ORIGO-RELEASES/,
# NEVER auto-unmounts. 'latest' is always a directory COPY (never a symlink) so it
# survives FAT/exFAT and reads cleanly on Linux.
#
set -euo pipefail

# --- Config ----------------------------------------------------------------
STICK_LABEL="sleal"   # volume label of the target USB stick

log()  { printf '\033[1;32m[release]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[release][WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[release][FATAL]\033[0m %s\n' "$*" >&2; exit 1; }

OS="$(uname -s)"
REAL_USER="${SUDO_USER:-$USER}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_SCRIPT="${SCRIPT_DIR}/origo-vnc-reset.sh"
SRC_CHANGELOG="${SCRIPT_DIR}/CHANGELOG.md"

[ -f "$SRC_SCRIPT" ]    || die "origo-vnc-reset.sh not found next to release.sh"
[ -f "$SRC_CHANGELOG" ] || die "CHANGELOG.md not found next to release.sh"

# --- Cross-platform sha256 -------------------------------------------------
# Prefer GNU coreutils sha256sum; fall back to BSD/macOS `shasum -a 256`.
# Both emit "<hash>  <file>" and both support `-c <sumfile>`.
if command -v sha256sum >/dev/null 2>&1; then
  SHA_CMD=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  SHA_CMD=(shasum -a 256)
else
  die "No sha256 tool found (need sha256sum or shasum)."
fi
log "OS: ${OS} | hash tool: ${SHA_CMD[*]}"

# --- Read version from the script header -----------------------------------
VERSION="$(grep -m1 '^# Version:' "$SRC_SCRIPT" | awk '{print $3}')"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  die "Could not parse semver from '# Version:' line (got '${VERSION}')."
fi
log "Release version: v${VERSION}"

# --- Filesystem detection (for WARNING only; never decides symlink vs copy) -
fs_detect() {
  local mp="$1"
  if [ "$OS" = "Darwin" ]; then
    # mount line looks like: /dev/disk4s2 on /Volumes/sleal (exfat, local, ...)
    mount | grep -F " on ${mp} " | sed -n 's/.*(\([^,)]*\).*/\1/p' | head -n1
  else
    findmnt -no FSTYPE "$mp" 2>/dev/null \
      || lsblk -no FSTYPE "$(findmnt -no SOURCE "$mp" 2>/dev/null)" 2>/dev/null | head -n1
  fi
}

# --- Locate the stick -------------------------------------------------------
roots=()
if [ "$OS" = "Darwin" ]; then
  roots=(/Volumes)
else
  roots=("/media/${REAL_USER}" "/run/media/${REAL_USER}")
fi

# First try the configured label directly.
MOUNT=""
for r in "${roots[@]}"; do
  if [ -d "${r}/${STICK_LABEL}" ]; then MOUNT="${r}/${STICK_LABEL}"; break; fi
done

# Otherwise list real removable-looking volumes and ask. Skip system volumes/symlinks.
if [ -z "$MOUNT" ]; then
  candidates=()
  for r in "${roots[@]}"; do
    [ -d "$r" ] || continue
    for m in "$r"/*; do
      [ -d "$m" ] || continue
      [ -L "$m" ] && continue                       # skip symlinks (e.g. "Macintosh HD")
      case "$(basename "$m")" in
        "Macintosh HD"|"Macintosh HD - Data"|com.apple.*|.timemachine) continue ;;
      esac
      candidates+=("$m")
    done
  done

  case "${#candidates[@]}" in
    0) die "No '${STICK_LABEL}' volume and no other mounted media found under: ${roots[*]}" ;;
    *)
      warn "Volume labelled '${STICK_LABEL}' not found — pick the target manually:"
      select choice in "${candidates[@]}"; do
        if [ -n "${choice:-}" ]; then MOUNT="$choice"; break; fi
        echo "Invalid selection."
      done
      ;;
  esac
fi
log "Target stick: ${MOUNT}"
[ -w "$MOUNT" ] || die "Target ${MOUNT} is not writable — try: sudo ./release.sh"

# --- FS warning -------------------------------------------------------------
FSTYPE="$(fs_detect "$MOUNT" || true)"
[ -n "$FSTYPE" ] || FSTYPE="unknown"
log "Filesystem detected: ${FSTYPE}"
case "$FSTYPE" in
  apfs|hfs|hfsplus|hfs+)
    warn "============================================================"
    warn " ${FSTYPE} is an Apple-native filesystem. The Origo is LINUX"
    warn " and may NOT mount it without an extra driver. Recommend you"
    warn " reformat this stick as exFAT before taking it to the PWS."
    warn " (Not aborting — your call.)"
    warn "============================================================"
    ;;
esac

# --- Build the release tree -------------------------------------------------
REL_ROOT="${MOUNT}/ORIGO-RELEASES"
VDIR="${REL_ROOT}/v${VERSION}"
if ! mkdir -p "$VDIR" 2>/dev/null; then
  die "Cannot create ${VDIR} (permission?). Try: sudo ./release.sh"
fi

cp -f "$SRC_SCRIPT"    "${VDIR}/origo-vnc-reset.sh"
cp -f "$SRC_CHANGELOG" "${VDIR}/CHANGELOG.md"
chmod +x "${VDIR}/origo-vnc-reset.sh" 2>/dev/null || true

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

# --- Checksums --------------------------------------------------------------
( cd "$VDIR" && "${SHA_CMD[@]}" origo-vnc-reset.sh CHANGELOG.md README.md > SHA256SUMS )
log "Generated SHA256SUMS."

# --- 'latest' as a directory COPY (never a symlink) -------------------------
rm -rf "${REL_ROOT}/latest"
cp -a "$VDIR" "${REL_ROOT}/latest"
log "Updated 'latest' (copy of v${VERSION})."

log "Flushing to disk before verification..."
sync

# --- Read-back verification (CRITICAL) --------------------------------------
# Re-read the files FROM the stick and confirm hashes. Never declare success on
# an unverified write.
log "Read-back verification of v${VERSION} (from the stick):"
if ! ( cd "$VDIR" && "${SHA_CMD[@]}" -c SHA256SUMS ); then
  die "Read-back verification FAILED in ${VDIR} — do NOT trust this release."
fi
log "Read-back verification of latest/ (from the stick):"
if ! ( cd "${REL_ROOT}/latest" && "${SHA_CMD[@]}" -c SHA256SUMS ); then
  die "latest/ does not match v${VERSION} — do NOT trust this release."
fi
log "All read-back checks OK (vX.Y.Z and latest/ match recorded hashes)."

sync

# --- Summary ----------------------------------------------------------------
SCRIPT_HASH="$("${SHA_CMD[@]}" "${VDIR}/origo-vnc-reset.sh" | awk '{print $1}')"
echo
log "================= RELEASE COMPLETE ================="
log " OS              : ${OS}"
log " Version written : v${VERSION}"
log " Stick           : ${MOUNT}  (FS: ${FSTYPE})"
log " Path on stick   : ${VDIR}"
log " Script SHA256   : ${SCRIPT_HASH}"
log " latest/         : copy of v${VERSION}"
log "==================================================="
warn "Data is flushed (sync done). It is now safe to remove the stick."
warn "This script did NOT unmount it — eject manually when ready."
