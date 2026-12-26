#!/usr/bin/env bash
# podman-run.sh — run a command (typically an untrusted target) in a
# rootless Podman container with a read-only rootfs and no network.
#
# Usage: podman-run.sh [--network] [--timeout N] -- argv...
#   IMAGE          env, default localhost/untrusted-lab:arch
#                  (build: podman build -t localhost/untrusted-lab:arch container/)
#                  For quick checks with a static binary,
#                  UNTRUSTED_LAB_IMAGE=docker.io/library/alpine:latest works too.
#
# Binds: project targets/ -> /targets (ro), project work/ -> /work (rw).
# All capabilities dropped, no-new-privileges, memory/pids capped.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
IMAGE="${UNTRUSTED_LAB_IMAGE:-localhost/untrusted-lab:arch}"
TIMEOUT=30
NETWORK=none

while [[ $# -gt 0 ]]; do
  case "$1" in
    --network) NETWORK=host; shift ;;
    --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift 2 ;;
    --) shift; break ;;
    -*) echo "podman-run: unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "usage: $0 [--network] [--timeout N] -- argv..." >&2
  exit 2
fi
case "$TIMEOUT" in
  ''|*[!0-9]*) echo "podman-run: --timeout must be a positive integer" >&2; exit 2 ;;
esac

mkdir -p "$PROJECT_ROOT/work" "$PROJECT_ROOT/targets"

set +e
timeout -k 5s "${TIMEOUT}s" podman run --rm \
  --network "$NETWORK" \
  --read-only \
  --tmpfs /tmp \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --memory "${UNTRUSTED_LAB_MEMORY:-512m}" \
  --pids-limit "${UNTRUSTED_LAB_PIDS:-64}" \
  -v "$PROJECT_ROOT/targets:/targets:ro" \
  -v "$PROJECT_ROOT/work:/work" \
  -w /work \
  "$IMAGE" "$@"
STATUS=$?
set -e
exit "$STATUS"
