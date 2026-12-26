#!/usr/bin/env bash
# verify.sh — smoke-check every isolation layer of untrusted-lab.
# Exit 0 only if all non-skippable checks pass. Podman check runs only when
# its image is already present (set VERIFY_PODMAN_IMAGE to use another image;
# a static glibc binary sample is (re)built for it).
set -uo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"
PASS=0; FAIL=0; SKIP=0

ok()   { PASS=$((PASS+1)); echo "PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL  $1"; }
skip() { SKIP=$((SKIP+1)); echo "SKIP  $1"; }

check() { # check <name> <command...>
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}

echo "== syntax =="
check "bash -n sandbox-run.sh"   bash -n tools/sandbox-run.sh
check "bash -n podman-run.sh"    bash -n container/podman-run.sh
check "bash -n verify.sh"        bash -n scripts/verify.sh
check "py_compile relay.py"      python3 -m py_compile tools/relay.py
check "config present"           test -f .opencode/opencode.jsonc
check "AGENTS.md present"        test -f AGENTS.md

echo "== sample build (host, our own code) =="
mkdir -p work/sample-src work/sample artifacts/traces artifacts/runs runtime
cat > work/sample-src/hello.c <<'EOF'
#include <stdio.h>
int main(void) { puts("hello from sandbox sample"); return 42; }
EOF
if gcc -O1 -o work/sample/hello work/sample-src/hello.c 2>/dev/null \
   && gcc -static -O1 -o targets/hello-static work/sample-src/hello.c 2>/dev/null; then
  ok "gcc build sample + static sample"
else
  bad "gcc build sample + static sample"
fi

echo "== layer 1: bwrap sandbox =="
OUT="$(tools/sandbox-run.sh -- /usr/bin/echo sandbox-echo-ok 2>/dev/null)" && [[ "$OUT" == "sandbox-echo-ok" ]] \
  && ok "sandbox echo" || bad "sandbox echo"

OUT="$(tools/sandbox-run.sh -- /work/sample/hello 2>/dev/null)"; STATUS=$?
[[ "$OUT" == "hello from sandbox sample" && $STATUS -eq 42 ]] \
  && ok "sandbox sample exit propagation (42)" || bad "sandbox sample exit propagation (got status=$STATUS out=$OUT)"

TRACE_OUT="$(tools/sandbox-run.sh --strace --timeout 15 -- /work/sample/hello 2>&1 >/dev/null)"
TRACE_FILE="$(printf '%s\n' "$TRACE_OUT" | sed -n 's/^TRACE_FILE=//p' | head -1)"
if [[ -n "$TRACE_FILE" && -f "$TRACE_FILE" ]] \
   && grep -q 'write(1' "$TRACE_FILE" && grep -q 'exit_group' "$TRACE_FILE"; then
  ok "sandbox --strace capture ($TRACE_FILE)"
else
  bad "sandbox --strace capture (TRACE_FILE=$TRACE_FILE)"
fi

if tools/sandbox-run.sh --timeout 10 -- /usr/bin/curl -m 3 -s http://example.com/ >/dev/null 2>&1; then
  bad "sandbox has no network by default (curl unexpectedly succeeded)"
else
  ok "sandbox has no network by default"
fi

echo "== layer 2: exec relay =="
# Dedicated test socket: never touch the persistent daemon's relay.sock.
export UNTRUSTED_LAB_RELAY_SOCKET="$PROJECT_ROOT/runtime/relay-verify.sock"
rm -f "$UNTRUSTED_LAB_RELAY_SOCKET"
python3 tools/relay.py serve >artifacts/runs/relay-verify.log 2>&1 &
RELAY_PID=$!
trap 'kill "$RELAY_PID" 2>/dev/null || true' EXIT

sleep 1
check "relay ping" python3 tools/relay.py ping

OUT="$(python3 tools/relay.py run -- /bin/echo relay-echo-ok 2>/dev/null)" && [[ "$OUT" == "relay-echo-ok" ]] \
  && ok "relay run echo" || bad "relay run echo"

python3 tools/relay.py run -- /bin/false >/dev/null 2>&1; [[ $? -eq 1 ]] \
  && ok "relay exit propagation (false=1)" || bad "relay exit propagation"

MARKER="MARKER_SECRET_DO_NOT_LOG"
python3 tools/relay.py run --strace --timeout 15 -- /work/sample/hello "$MARKER" >/dev/null 2>&1
if grep -q "$MARKER" artifacts/relay-audit.jsonl 2>/dev/null; then
  bad "relay audit must not contain full argv"
else
  ok "relay audit has no full argv"
fi
grep -q '"argv0":"/work/sample/hello"' artifacts/relay-audit.jsonl 2>/dev/null \
  && ok "relay audit records argv0/argc" || bad "relay audit records argv0/argc"

kill "$RELAY_PID" 2>/dev/null || true
wait "$RELAY_PID" 2>/dev/null || true
trap - EXIT
[[ ! -S "$UNTRUSTED_LAB_RELAY_SOCKET" ]] \
  && ok "relay socket removed on shutdown" || bad "relay socket removed on shutdown"

echo "== layer 3: podman =="
PODMAN_IMAGE="${VERIFY_PODMAN_IMAGE:-docker.io/library/alpine:latest}"
if podman image exists "$PODMAN_IMAGE" 2>/dev/null; then
  OUT="$(UNTRUSTED_LAB_IMAGE="$PODMAN_IMAGE" container/podman-run.sh --timeout 20 -- /targets/hello-static 2>/dev/null)"
  [[ "$OUT" == "hello from sandbox sample" ]] \
    && ok "podman static sample ($PODMAN_IMAGE)" || bad "podman static sample (out=$OUT)"
else
  skip "podman image $PODMAN_IMAGE not present (pull it or set VERIFY_PODMAN_IMAGE)"
fi

echo "== summary: pass=$PASS fail=$FAIL skip=$SKIP =="
[[ $FAIL -eq 0 ]]
