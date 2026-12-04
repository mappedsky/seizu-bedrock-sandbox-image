#!/usr/bin/env python3
"""Check that the agent image's tools run where Seizu's coding agent runs them.

Each tool is run through the protocol's ``exec`` operations, as Seizu runs every
remediation phase, under both a plain and a login shell, as the image's user.
The CLIs must also be read-only to that user, so a session cannot replace them.

Standard library only.
"""

import argparse
import base64
import json
import shlex
import sys
import urllib.request
from typing import Any

PROTOCOL = "seizu-sandbox/1"
TOOLS = ["git", "gh", "node", "npm", "uv", "claude", "codex", "opencode"]
SCRIPT = "\n".join(
    [
        "set -eu",
        *(f'command -v {tool} >/dev/null || {{ echo "missing {tool}"; exit 1; }}' for tool in TOOLS),
        "git --version",
        "gh --version | head -1",
        'echo "node $(node --version)"',
        'echo "npm $(npm --version)"',
        "uv --version",
        "claude --version",
        "codex --version",
        'echo "opencode $(opencode --version)"',
        'for cli in claude codex opencode; do bin="$(readlink -f "$(command -v "$cli")")";'
        ' if [ -w "$bin" ]; then echo "$cli is writable by $(id -u)"; exit 1; fi; done',
    ]
)


def call(url: str, op: str, args: dict[str, Any]) -> dict[str, Any]:
    body = json.dumps({"protocol": PROTOCOL, "op": op, "args": args, "timeout_seconds": 60}).encode()
    request = urllib.request.Request(f"{url}/invocations", data=body, method="POST")  # noqa: S310 -- caller-chosen URL
    with urllib.request.urlopen(request, timeout=90) as response:  # noqa: S310 -- caller-chosen URL
        parsed: dict[str, Any] = json.loads(response.read())
    if parsed.get("ok") is not True:
        raise SystemExit(f"{op} failed: {parsed.get('error')!r}")
    result: dict[str, Any] = parsed["result"]
    return result


def run(url: str, command_id: str, command: str) -> tuple[int | None, str]:
    call(url, "exec_start", {"id": command_id, "command": command})
    offset, done, output, exit_code = 0, False, b"", None
    try:
        while not done:
            read = call(url, "exec_read", {"id": command_id, "offset": offset, "wait_seconds": 20})
            output += base64.b64decode(read["output_b64"])
            offset, done, exit_code = read["next_offset"], read["done"], read.get("exit_code")
    finally:
        call(url, "exec_kill", {"id": command_id})
    return exit_code, output.decode("utf-8", errors="replace")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    args = parser.parse_args()
    if "exec" not in call(args.url, "hello", {}).get("capabilities", []):
        print("FAIL  the image does not offer exec", file=sys.stderr)
        return 1
    failed = False
    for command_id, command in (("tools", SCRIPT), ("tools-login", f"bash -lc {shlex.quote(SCRIPT)}")):
        exit_code, output = run(args.url, command_id, command)
        status = "ok  " if exit_code == 0 else "FAIL"
        failed = failed or exit_code != 0
        print(f"{status}  {command_id} (exit {exit_code})")
        print("".join(f"      {line}\n" for line in output.splitlines()), end="")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
