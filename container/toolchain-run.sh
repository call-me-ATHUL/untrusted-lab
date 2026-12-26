#!/usr/bin/env bash
# toolchain-run.sh — run a command in the combined Go + Clang + Rust image.
#
# Usage: toolchain-run.sh [--network] [--timeout N] [--rw] [-- package|command]
#   IMAGE   env, default localhost/toolchain:combined
#           (build: podman build -t localhost/toolchain:combined -f container/Containerfile.toolchain container/)
#
# Defaults: no network, read-only rootfs, all capabilities dropped,
# no-new-privileges, project work/ -> /work (rw) only. Unlike podman-run.sh
# this image is meant for building, so /work is writable and $HOME points at
# /work/home; use --rw for an interactive shell you can compile in.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
IMAGE="${TOOLCHAIN_IMAGE:-localhost/toolchain:combined}"
TIMEOUT=120
NETWORK=none

while [[ $# -gt 0 ]]; do
  case "$1" in
    --network) NETWORK=host; shift ;;
    --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift 2 ;;
    --) shift; break ;;
    -*) echo "toolchain-run: unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  set -- bash
fi
case "$TIMEOUT" in
  ''|*[!0-9]*) echo "toolchain-run: --timeout must be a positive integer" >&2; exit 2 ;;
esac

mkdir -p "$PROJECT_ROOT/work/home"

set +e
timeout -k 5s "${TIMEOUT}s" podman run --rm -i \
  --network "$NETWORK" \
  --userns=keep-id \
  --read-only \
  --tmpfs /tmp \
  --tmpfs /run \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --memory "${TOOLCHAIN_MEMORY:-2g}" \
  --pids-limit "${TOOLCHAIN_PIDS:-256}" \
  -e HOME=/work/home \
  -e GOFLAGS=-mod=mod \
  -v "$PROJECT_ROOT/work:/work" \
  -w /work \
  "$IMAGE" "$@"
STATUS=$?
set -e
exit "$STATUS"
