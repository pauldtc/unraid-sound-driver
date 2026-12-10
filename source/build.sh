#!/bin/bash
# Builds the Sound Driver package for an Unraid release inside Docker.
#
#   source/build.sh 7.4.1                 download Unraid 7.4.1 and build for it
#   source/build.sh --boot /boot          on an Unraid server: build for the
#                                         release on its flash drive
#
# Output: build-output/sound-<date>-<kernel>-1.txz and .md5 (upload both to a
# GitHub release tagged with the kernel version, e.g. 6.18.64-Unraid).
# Downloads and the kernel tree are kept in the Docker volume
# unraid-sound-build; remove it with: docker volume rm unraid-sound-build
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$(dirname "$SRC_DIR")/build-output"
# Must be the GCC that built the Unraid kernel (CONFIG_CC_VERSION_TEXT);
# compile.sh stops and names the right image if it isn't.
GCC_IMAGE="gcc:16.2.0"
VOLUME="unraid-sound-build"
ARGS=()
BOOT_DIR=""

usage() {
  cat <<EOF
Usage: build.sh (VERSION | --boot DIR) [options]

  VERSION               Unraid release to build for, e.g. 7.4.1
  --boot DIR            use bzroot and bzmodules from DIR instead of downloading
  --out DIR             output directory (default: $OUT_DIR)
  --gcc-image IMAGE     container image to build with (default: $GCC_IMAGE)
  --jobs N              parallel build jobs (default: all CPUs)
  --config-only         only check the kernel config, don't build
  --allow-gcc-mismatch  build even if GCC differs from Unraid's
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --boot) BOOT_DIR="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --gcc-image) GCC_IMAGE="$2"; shift 2 ;;
    --jobs) ARGS+=(--jobs "$2"); shift 2 ;;
    --config-only|--allow-gcc-mismatch) ARGS+=("$1"); shift ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; exit 1 ;;
    *) ARGS+=(--unraid "$1"); shift ;;
  esac
done
if [ -z "$BOOT_DIR" ] && [[ " ${ARGS[*]-} " != *" --unraid "* ]]; then
  usage >&2
  exit 1
fi

command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }
mkdir -p "$OUT_DIR"

# Git Bash on Windows: stop MSYS from rewriting container paths, and give
# Docker Desktop Windows paths for the bind mounts.
export MSYS_NO_PATHCONV=1
host_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

MOUNTS=(-v "$(host_path "$SRC_DIR"):/src:ro" -v "$(host_path "$OUT_DIR"):/out" -v "$VOLUME:/build")
if [ -n "$BOOT_DIR" ]; then
  MOUNTS+=(-v "$(host_path "$BOOT_DIR"):/unraid-boot:ro")
  ARGS+=(--boot /unraid-boot)
fi
if [ "$(uname -s)" = Linux ]; then
  ARGS+=(--chown "$(id -u):$(id -g)")
fi

TTY=()
[ -t 1 ] && TTY=(-t)
# Optional version overrides for the ALSA and ncurses sources (default: the
# versions Unraid ships), e.g. ALSA_UTILS_VERSION=1.2.17 source/build.sh 7.5.0
ENVS=(-e ALSA_LIB_VERSION -e ALSA_UTILS_VERSION -e NCURSES_VERSION)
exec docker run --rm "${TTY[@]}" "${ENVS[@]}" "${MOUNTS[@]}" "$GCC_IMAGE" bash /src/compile.sh "${ARGS[@]}"
