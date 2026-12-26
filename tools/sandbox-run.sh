#!/usr/bin/env bash
# sandbox-run.sh — run a command (typically an untrusted target) under bwrap.
#
# Usage: sandbox-run.sh [--strace] [--timeout N] [--network] -- argv...
#   --strace     trace syscalls (-f) into work/.traces/, then move the log to
#                artifacts/traces/ and print TRACE_FILE=<path> on stderr
#   --timeout N  seconds before SIGKILL (default 30; also applied inside via timeout)
#   --network    share the host network namespace (default: unshared/no network)
#
# Sandbox view: /usr ro, /targets ro (project targets/), /work rw (project
# work/), tmpfs /tmp and /home, fresh /proc and /dev, cleared environment.
# The target's exit code is propagated; TRACE_FILE (if any) is on stderr.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
WORK_DIR="$PROJECT_ROOT/work"
TARGETS_DIR="$PROJECT_ROOT/targets"
TRACES_DIR="$PROJECT_ROOT/artifacts/traces"
STRACE=0
TIMEOUT=30
NETWORK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --strace) STRACE=1; shift ;;
    --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift 2 ;;
    --network) NETWORK=1; shift ;;
    --) shift; break ;;
    -*) echo "sandbox-run: unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "usage: $0 [--strace] [--timeout N] [--network] -- argv..." >&2
  exit 2
fi
case "$TIMEOUT" in
  ''|*[!0-9]*) echo "sandbox-run: --timeout must be a positive integer" >&2; exit 2 ;;
esac
if [[ "$TIMEOUT" -lt 1 || "$TIMEOUT" -gt 600 ]]; then
  echo "sandbox-run: --timeout must be 1..600" >&2
  exit 2
fi

mkdir -p "$WORK_DIR/.traces" "$TRACES_DIR"
TRACE_NAME=""
CMD=("$@")
if [[ "$STRACE" -eq 1 ]]; then
  TRACE_NAME="trace-$(date +%Y%m%dT%H%M%S)-$$.log"
  CMD=(strace -f -tt -o "/work/.traces/$TRACE_NAME" -- "$@")
fi

NET_ARGS=(--unshare-net)
if [[ "$NETWORK" -eq 1 ]]; then
  NET_ARGS=()
  RESOLV_ARGS=(--ro-bind /etc/resolv.conf /etc/resolv.conf)
else
  RESOLV_ARGS=()
fi

set +e
timeout -k 5s "${TIMEOUT}s" bwrap \
  --clearenv \
  --setenv PATH /usr/local/bin:/usr/bin:/bin \
  --setenv HOME /tmp \
  --setenv LANG C.UTF-8 \
  --setenv TZ UTC \
  --ro-bind /usr /usr \
  --symlink usr/lib /lib \
  --symlink usr/lib64 /lib64 \
  --symlink usr/bin /bin \
  --symlink usr/bin /sbin \
  "${RESOLV_ARGS[@]}" \
  --proc /proc \
  --dev /dev \
  --tmpfs /tmp \
  --tmpfs /home \
  --dir /home/lab \
  --ro-bind "$TARGETS_DIR" /targets \
  --bind "$WORK_DIR" /work \
  --unshare-pid \
  --unshare-ipc \
  --unshare-uts \
  "${NET_ARGS[@]}" \
  --hostname untrusted-lab \
  --die-with-parent \
  --new-session \
  --chdir /work \
  -- "${CMD[@]}"
STATUS=$?
set -e

if [[ "$STRACE" -eq 1 && -n "$TRACE_NAME" && -f "$WORK_DIR/.traces/$TRACE_NAME" ]]; then
  mv "$WORK_DIR/.traces/$TRACE_NAME" "$TRACES_DIR/$TRACE_NAME"
  echo "TRACE_FILE=$TRACES_DIR/$TRACE_NAME" >&2
fi

exit "$STATUS"
