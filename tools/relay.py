#!/usr/bin/env python3
"""relay.py — minimal exec relay for untrusted-lab.

A tiny unix-socket daemon (``serve``) that runs commands through the
project sandbox wrapper (``tools/sandbox-run.sh``, bwrap) and returns the
result to a CLI client (``ping`` / ``run``). Stdlib only, no shell anywhere:
argv lists only, ``subprocess`` with list form.

Trust model: this daemon itself executes on the host as the invoking user,
so it is *not* the security boundary — the bwrap sandbox is. The unix
socket (created 0600 inside a 0700 directory) is the access boundary for
who may ask the relay to run sandboxed commands. There is intentionally no
TCP listener. Audit lines record argv0/argc only, never full argv or env,
so secrets passed as arguments are not written to disk by the relay
(don't pass secrets as arguments at all).

Protocol: one newline-delimited JSON object per connection.
  {"op": "ping"}                              -> {"ok": true}
  {"op": "run", "argv": [...], "strace": bool,
   "timeout": int, "network": bool}          -> {"ok": true, "exit_code": int,
      "stdout": str, "stderr": str, "truncated": bool, "duration_ms": int,
      "trace_file": str | null}
Errors: {"ok": false, "error": "..."}.

Env overrides: UNTRUSTED_LAB_ROOT, UNTRUSTED_LAB_SANDBOX,
UNTRUSTED_LAB_RELAY_SOCKET.
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

MAX_OUTPUT_BYTES = 65_536
EXIT_CONN_FAILURE = 69


def project_root() -> Path:
    env = os.environ.get("UNTRUSTED_LAB_ROOT")
    if env:
        return Path(env)
    return Path(__file__).resolve().parent.parent


def sandbox_path(root: Path) -> Path:
    env = os.environ.get("UNTRUSTED_LAB_SANDBOX")
    if env:
        return Path(env)
    return root / "tools" / "sandbox-run.sh"


def default_socket(root: Path) -> Path:
    env = os.environ.get("UNTRUSTED_LAB_RELAY_SOCKET")
    if env:
        return Path(env)
    return root / "runtime" / "relay.sock"


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def truncate(text: str) -> tuple[str, bool]:
    data = text.encode("utf-8", "replace")
    if len(data) <= MAX_OUTPUT_BYTES:
        return text, False
    return data[:MAX_OUTPUT_BYTES].decode("utf-8", "replace"), True


# --------------------------------------------------------------------------
# Server
# --------------------------------------------------------------------------

class RelayServer:
    def __init__(self, root: Path, sock_path: Path) -> None:
        self.root = root
        self.sock_path = sock_path
        self.sandbox = sandbox_path(root)
        self.audit_path = root / "artifacts" / "relay-audit.jsonl"
        self._stopped = False

    # -- audit -------------------------------------------------------------
    def audit(self, record: dict) -> None:
        try:
            self.audit_path.parent.mkdir(parents=True, exist_ok=True)
            with self.audit_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(record, separators=(",", ":")) + "\n")
        except OSError as exc:  # audit must never break a run
            print(f"relay: audit write failed: {exc}", file=sys.stderr)

    # -- request handling ----------------------------------------------------
    def handle(self, raw: bytes) -> dict:
        try:
            request = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return {"ok": False, "error": "malformed JSON request"}
        if not isinstance(request, dict):
            return {"ok": False, "error": "request must be a JSON object"}
        op = request.get("op")
        if op == "ping":
            return {"ok": True}
        if op == "run":
            return self.run_command(request)
        return {"ok": False, "error": f"unknown op: {op!r}"}

    def run_command(self, request: dict) -> dict:
        argv = request.get("argv")
        if (
            not isinstance(argv, list)
            or not argv
            or not all(isinstance(a, str) and a for a in argv)
        ):
            return {"ok": False, "error": "argv must be a non-empty list of non-empty strings"}
        strace = bool(request.get("strace", False))
        network = bool(request.get("network", False))
        timeout = request.get("timeout", 30)
        if isinstance(timeout, bool) or not isinstance(timeout, int) or not (1 <= timeout <= 600):
            return {"ok": False, "error": "timeout must be an integer in 1..600"}

        cmd: list[str] = [str(self.sandbox)]
        if strace:
            cmd.append("--strace")
        cmd += ["--timeout", str(timeout)]
        if network:
            cmd.append("--network")
        cmd.append("--")
        cmd += argv

        started = time.monotonic()
        try:
            proc = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                timeout=timeout + 10,
                shell=False,
            )
            exit_code = proc.returncode
            stdout, stderr = proc.stdout, proc.stderr
        except subprocess.TimeoutExpired as exc:
            exit_code = 124
            stdout = exc.stdout.decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            stderr = exc.stderr.decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            stderr += f"\nrelay: sandbox exceeded timeout ({timeout + 10}s hard kill)\n"
        except OSError as exc:
            return {"ok": False, "error": f"failed to launch sandbox wrapper: {exc}"}
        duration_ms = int((time.monotonic() - started) * 1000)

        trace_file: str | None = None
        for line in stderr.splitlines():
            if line.startswith("TRACE_FILE="):
                trace_file = line.removeprefix("TRACE_FILE=").strip() or None

        out_text, out_cut = truncate(stdout)
        err_text, err_cut = truncate(stderr)

        self.audit(
            {
                "ts": utc_now(),
                "op": "run",
                "argv0": argv[0],
                "argc": len(argv),
                "strace": strace,
                "network": network,
                "timeout": timeout,
                "exit_code": exit_code,
                "duration_ms": duration_ms,
            }
        )
        return {
            "ok": True,
            "exit_code": exit_code,
            "stdout": out_text,
            "stderr": err_text,
            "truncated": out_cut or err_cut,
            "duration_ms": duration_ms,
            "trace_file": trace_file,
        }

    # -- serve loop ------------------------------------------------------------
    def serve(self) -> int:
        self.sock_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.sock_path.parent, 0o700)
        except OSError:
            pass
        if self.sock_path.exists():
            self.sock_path.unlink()

        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.sock_path))
        os.chmod(self.sock_path, 0o600)
        server.listen(16)
        server.settimeout(0.5)

        def stop(_signum, _frame):  # noqa: ANN001 - signal handler signature
            self._stopped = True

        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        print(f"relay: listening on {self.sock_path}", file=sys.stderr)
        try:
            while not self._stopped:
                try:
                    conn, _ = server.accept()
                except TimeoutError:
                    continue
                except OSError:
                    if self._stopped:
                        break
                    raise
                with conn:
                    data = b""
                    while b"\n" not in data and len(data) < 1_048_576:
                        chunk = conn.recv(65_536)
                        if not chunk:
                            break
                        data += chunk
                    if not data.strip():
                        continue
                    response = self.handle(data.split(b"\n", 1)[0])
                    conn.sendall(json.dumps(response).encode("utf-8") + b"\n")
        finally:
            server.close()
            try:
                self.sock_path.unlink()
            except FileNotFoundError:
                pass
            print("relay: stopped, socket removed", file=sys.stderr)
        return 0


# --------------------------------------------------------------------------
# Client
# --------------------------------------------------------------------------

def send_request(sock_path: Path, request: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(660)
        sock.connect(str(sock_path))
        sock.sendall(json.dumps(request).encode("utf-8") + b"\n")
        data = b""
        while b"\n" not in data:
            chunk = sock.recv(65_536)
            if not chunk:
                break
            data += chunk
    return json.loads(data.split(b"\n", 1)[0].decode("utf-8"))


def client_fail(message: str) -> int:
    print(f"relay client: {message}", file=sys.stderr)
    print(
        "hint: start the relay with: python3 tools/relay.py serve",
        file=sys.stderr,
    )
    return EXIT_CONN_FAILURE


def cmd_ping(sock_path: Path) -> int:
    try:
        response = send_request(sock_path, {"op": "ping"})
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        return client_fail(f"cannot reach relay at {sock_path}: {exc}")
    if not response.get("ok"):
        print(f"relay client: ping failed: {response.get('error')}", file=sys.stderr)
        return 1
    print("ok")
    return 0


def cmd_run(sock_path: Path, args: argparse.Namespace) -> int:
    if not args.argv:
        print("relay client: no command given after --", file=sys.stderr)
        return 2
    request = {
        "op": "run",
        "argv": list(args.argv),
        "strace": bool(args.strace),
        "timeout": args.timeout,
        "network": bool(args.network),
    }
    try:
        response = send_request(sock_path, request)
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        return client_fail(f"cannot reach relay at {sock_path}: {exc}")
    if not response.get("ok"):
        print(f"relay client: relay rejected request: {response.get('error')}", file=sys.stderr)
        return 1
    sys.stdout.write(response.get("stdout", ""))
    sys.stderr.write(response.get("stderr", ""))
    if response.get("trace_file"):
        print(f"TRACE_FILE={response['trace_file']}", file=sys.stderr)
    if response.get("truncated"):
        print("relay client: note: output was truncated at 64 KiB", file=sys.stderr)
    return int(response.get("exit_code", 1))


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="relay.py",
        description="Exec relay for untrusted-lab: runs commands through tools/sandbox-run.sh (bwrap).",
    )
    parser.add_argument("--socket", type=Path, default=None, help="unix socket path (default: <root>/runtime/relay.sock)")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("serve", help="run the relay daemon (foreground; stop with Ctrl-C/SIGTERM)")

    ping = sub.add_parser("ping", help="check the relay is reachable")
    ping.add_argument("--socket", type=Path, default=None)

    run = sub.add_parser("run", help="run a command in the sandbox via the relay")
    run.add_argument("--socket", type=Path, default=None)
    run.add_argument("--strace", action="store_true", help="capture a syscall trace")
    run.add_argument("--timeout", type=int, default=30, help="seconds (1..600, default 30)")
    run.add_argument("--network", action="store_true", help="allow network (default: none)")
    run.add_argument("argv", nargs=argparse.REMAINDER, help="command and args, after --")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    root = project_root()
    sock_path = args.socket or default_socket(root)

    if args.command == "serve":
        return RelayServer(root, sock_path).serve()
    if args.command == "ping":
        return cmd_ping(sock_path)
    if args.command == "run":
        # argparse.REMAINDER keeps the leading \"--\"; strip it.
        rest = list(args.argv)
        if rest and rest[0] == "--":
            rest = rest[1:]
        args.argv = rest
        return cmd_run(sock_path, args)
    parser.error("unknown command")  # unreachable; argparse enforces choices
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
