# targets/

Drop untrusted samples here. This directory is bind-mounted **read-only** as
`/targets` inside the sandbox/container, is git-ignored, and agents are
permission-denied from editing it. Nothing here may be executed directly on
the host — use `tools/sandbox-run.sh`, `tools/relay.py`, or
`container/podman-run.sh` (see `../AGENTS.md`).
