# Changelog

All notable changes to `origo-vnc-reset.sh` are documented here.
Versions follow SemVer. Only features actually present in the file are listed.

## [0.1.1] - 2026-06-02

- release.sh: cross-platform stick detection (macOS /Volumes + Linux /media,/run/media)
- release.sh: sha256 helper falls back shasum -a 256 when sha256sum absent
- release.sh: latest/ always a directory copy (exFAT/FAT have no symlinks)
- release.sh: FS detection warns on apfs/hfs (won't mount on Origo Linux)

## [0.1.0] - 2026-06-02

- clean teardown + fresh reinstall of RealVNC Server (service mode)
- atomic idempotent direct-connection auth (Authentication=SystemAuth,VncAuth), no secret on disk
- display stack (xorg.conf / edid-nvidia.bin) backed up before teardown, restored after + in verify
- resilience layer: SSH + Tailscale + x11vnc + ipmitool + timeshift
- NVIDIA driver/kernel pinned via apt-mark hold (no install/remove/purge)
- shellcheck clean (exit 0)
