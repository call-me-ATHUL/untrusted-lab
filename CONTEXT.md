# untrusted-lab — context

A prepared OpenCode project for working on untrusted artifacts with layered
isolation. Created 2026-12-11. OpenCode must be launched with this directory
as the project Location for `.opencode/opencode.jsonc` to apply.

## Layers

| Layer | Mechanism | Network | Writable | Use for |
| --- | --- | --- | --- | --- |
| 0 Analysis | REA MCP, hash/file/strings | n/a | nothing | Unknown binaries, first pass |
| 1 Sandbox | `tools/sandbox-run.sh` (bwrap) | none (opt-in) | `work/` bind only | Running targets, strace/gdb |
| 2 Relay | `tools/relay.py` unix-socket daemon → layer 1 | none (opt-in) | `work/` bind only | Repeated agent-driven runs, audit log |
| 3 Container | `container/podman-run.sh` (rootless Podman) | none (opt-in) | `work/` bind only | Glibc targets needing isolation from host libs, cap-drop proof |
| 4 Host | direct shell (supervised ask) | host | host | Lab tooling only, never targets |

## Layout

- `targets/` — untrusted samples (read-only binds; git-ignored; never edit)
- `work/` — sandbox/container writable bind (`/work` inside); scratch, sample builds
- `artifacts/traces/` — strace output (`TRACE_FILE=` lines point here)
- `artifacts/runs/` — misc run evidence
- `artifacts/relay-audit.jsonl` — relay runs: ts, argv0, argc, flags, exit, duration (never full argv)
- `runtime/` — relay socket (`relay.sock`, 0600); denied to agents by config
- `tools/sandbox-run.sh` — bwrap runner: `[--strace] [--timeout N] [--network] -- argv...`
- `tools/relay.py` — `serve` daemon + `ping`/`run` client (see `--help`)
- `container/` — Podman profile: `Containerfile` (arch + strace/gdb) and `podman-run.sh`
- `container/Containerfile.toolchain` + `toolchain-run.sh` — combined Go + Clang
  (LLVM) + Rust image for building; `podman build -t localhost/toolchain:combined
  -f container/Containerfile.toolchain container/`, run via
  `container/toolchain-run.sh -- bash` (no network by default, `work/` → `/work`
  rw with `--userns=keep-id`)
- `scripts/verify.sh` — end-to-end smoke checks for all layers

## Tooling present on this machine

- Present: `strace`, `gdb`, `bwrap`, `systemd-run`, `unshare`, `podman` (rootless), `gcc`/`clang`, `python3`, `bun`, `node`
- Missing (do not install without asking): `ltrace`, `bpftrace`, `perf`, `sysdig`, `firejail`, `nsjail`, `npm`
- No Redis/Postgres/server DB is used; secrets stay out of this project entirely
  (mail credentials live in the mail-mcp local 0600 store, see AGENTS.md).

## Decisions log

- 2026-12-11: Supervised loop — sandbox/relay exec allowlisted, host shell asks,
  `sudo`/`pkexec`/`systemctl` denied. Project `filesystem` MCP scoped to this
  directory only (overrides global). REA/browse come from global config.
- 2026-12-11: Relay is a unix-socket daemon (no TCP port; loopback-only would
  still be a listening service on a hardened host). Socket perms are the
  boundary; bwrap is the execution boundary. Started 2026-12-11 as a
  transient user service (verified `ping` + `run`):
  `systemd-run --user --unit=untrusted-lab-relay --collect --property=WorkingDirectory=/home/athul/Projects/untrusted-lab python3 /home/athul/Projects/untrusted-lab/tools/relay.py serve`
  Stop (user terminal; agents are denied `systemctl` here):
  `systemctl --user stop untrusted-lab-relay`. Transient unit: restart it
  with the command above after reboot/logout. Without the daemon, use
  `tools/sandbox-run.sh` directly.
