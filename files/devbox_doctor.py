#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# ///
"""Is this devbox fit for agents to work on? Read-only, and costs no model tokens.

devbox-doctor
devbox-doctor --json
devbox-doctor --mcp fake=https://10.255.255.1/mcp  # probe an extra server
"""

import argparse
import json
import os
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import asdict, dataclass
from datetime import UTC, datetime, timedelta
from functools import partial
from pathlib import Path
from urllib.parse import urlsplit

HOME = Path.home()
COMMAND_TIMEOUT = 8
# Backstop for anything a command timeout doesn't cover, such as a stuck DNS lookup.
CHECK_TIMEOUT = 12
LOGIN_EXPIRY_WARNING = timedelta(days=3)


@dataclass
class Result:
    status: str  # ok, warn, fail or skip
    reason: str
    fix: str = ""


ok = partial(Result, "ok")
warn = partial(Result, "warn")
fail = partial(Result, "fail")
skip = partial(Result, "skip")


def run(*command: str, **env: str) -> tuple[int, str]:
    """Exit code and combined output. Kills the whole process group on timeout."""
    process = subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        env=os.environ | env,
        start_new_session=True,
    )
    try:
        output, _ = process.communicate(timeout=COMMAND_TIMEOUT)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        return 124, f"timed out after {COMMAND_TIMEOUT}s"
    return process.returncode, output.strip()


def last_line(output: str) -> str:
    return output.splitlines()[-1][:120] if output else "no output"


def tool(name: str, fix: str, probe: tuple[str, ...] = ("--version",)) -> Result:
    if not shutil.which(name):
        return fail("not on PATH", fix)
    # Without these, asking for a version can download pnpm or update Claude.
    code, output = run(
        name, *probe, COREPACK_ENABLE_NETWORK="0", DISABLE_AUTOUPDATER="1"
    )
    if code != 0:
        return fail(last_line(output), fix)
    return ok(output.splitlines()[0][:60] if output else "runs")


def sign_in(command: str, fix: str, *args: str) -> Result:
    """Passes on exit code 0. Output is dropped since it can name accounts or tokens."""
    if not shutil.which(command):
        return skip(f"{command} not installed")
    code, _ = run(command, *args)
    return ok("signed in") if code == 0 else fail(f"check exited {code}", fix)


def claude_auth() -> Result:
    if not shutil.which("claude"):
        return skip("claude not installed")
    fix = "claude auth login"
    code, output = run("claude", "auth", "status")
    try:
        status = json.loads(output)
    except json.JSONDecodeError:
        return fail(f"auth status exited {code} without JSON", fix)
    if not status.get("loggedIn"):
        return fail("not signed in", fix)
    if expires := status.get("loginExpiresAt"):
        left = datetime.fromisoformat(expires) - datetime.now(UTC)
        if left < LOGIN_EXPIRY_WARNING:
            return warn(f"login expires {expires[:10]}", fix)
    return ok("signed in")


def aws_identity() -> Result:
    if not shutil.which("aws"):
        return skip("aws not installed")
    code, output = run(
        "aws", "sts", "get-caller-identity", "--query", "Arn", "--output", "text"
    )
    if code != 0:
        return fail(last_line(output), "check the instance profile and AWS_* variables")
    return ok(output.split(":")[-1])


def orca_serve() -> Result:
    unit = "orca-serve.service"
    fix = f"journalctl --user -u {unit} -b"
    code, output = run(
        "systemctl", "--user", "show", unit, "-p", "LoadState,ActiveState"
    )
    if code != 0:
        return fail(last_line(output), "systemctl --user status")
    state = dict(line.split("=", 1) for line in output.splitlines())
    if state["LoadState"] == "not-found":
        return skip("unit not installed")
    if state["ActiveState"] != "active":
        return fail(f"service is {state['ActiveState']}", fix)
    _, journal = run(
        "journalctl", "--user", "-u", unit, "-b", "--no-pager", "-o", "cat"
    )
    if crashes := journal.count("Failed with result"):
        return warn(f"active, but failed {crashes} times since boot", fix)
    return ok("active")


def browser() -> Result:
    """Launches with the sandbox on and loads a page."""
    cache = HOME / ".cache/ms-playwright"
    installed = [
        shutil.which("google-chrome"),
        shutil.which("chromium"),
        *sorted(cache.glob("chromium_headless_shell-*/*/chrome-headless-shell"))[::-1],
        *sorted(cache.glob("chromium-*/*/chrome"))[::-1],
    ]
    binary = next((str(path) for path in installed if path), None)
    if not binary:
        return fail("no Chrome or Chromium found", "npx playwright install chromium")
    # A crashing Chrome would otherwise leave a core dump and a profile behind.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as profile:
        code, output = run(
            binary,
            "--headless",
            f"--user-data-dir={profile}",
            "--dump-dom",
            "data:text/html,<p>devbox-doctor</p>",
            XDG_CONFIG_HOME=profile,
            XDG_CACHE_HOME=profile,
        )
    if code == 0 and "<p>devbox-doctor</p>" in output:
        return ok(f"{Path(binary).name} loads a page with its sandbox on")
    if "No usable sandbox" in output:
        return fail(
            "No usable sandbox",
            f"add an AppArmor userns profile for {binary}",
        )
    if "shared libraries" in output:
        missing = re.search(r"(lib\S+?\.so[.\d]*)", output)
        return fail(
            f"missing {missing[1] if missing else 'shared libraries'}",
            "sudo npx playwright install-deps chromium",
        )
    return fail(
        f"exit {code}: {last_line(output)}",
        f"{binary} --headless --dump-dom about:blank",
    )


def probe_url(url: str, config: str) -> Result:
    """Any HTTP answer below 500 counts, 401 included: this tests reach, not auth."""
    host = urlsplit(url).hostname
    try:
        with urllib.request.urlopen(url, timeout=5) as response:
            status = response.status
    except urllib.error.HTTPError as error:
        status = error.code
    except (OSError, ValueError) as error:
        reason = getattr(error, "reason", error)
        return fail(f"{host} unreachable: {reason}", f"fix or remove it in {config}")
    if status >= 500:
        return fail(f"{host} returned {status}", f"fix or remove it in {config}")
    return ok(f"{host} answers ({status})")


def probe_command(command: str, config: str) -> Result:
    if shutil.which(command):
        return ok(f"{Path(command).name} found (server not started)")
    return fail(f"{command} not on PATH", f"fix or remove it in {config}")


def mcp_checks(extra: list[str]) -> list[tuple[str, Callable[[], Result]]]:
    """One check per configured server, across Claude Code, Codex and OpenCode."""
    configs = [
        ("claude", HOME / ".claude.json", json.loads, "mcpServers"),
        ("codex", HOME / ".codex/config.toml", tomllib.loads, "mcp_servers"),
        ("opencode", HOME / ".config/opencode/opencode.json", json.loads, "mcp"),
    ]
    checks = []
    for agent, path, parse, key in configs:
        if not path.exists():
            continue
        try:
            servers = parse(path.read_text()).get(key, {})
        except ValueError:
            checks.append((f"mcp {agent}", partial(warn, f"can't parse {path}")))
            continue
        for name, server in servers.items():
            if server.get("enabled") is False:
                continue
            if url := server.get("url"):
                check = partial(probe_url, url, str(path))
            else:
                command = server.get("command") or [""]
                command = command[0] if isinstance(command, list) else command
                check = partial(probe_command, command, str(path))
            checks.append((f"mcp {agent}/{name}", check))
    for spec in extra:
        name, _, url = spec.partition("=")
        checks.append((f"mcp {name}", partial(probe_url, url, "--mcp")))
    return checks


def idle_stop() -> Result:
    if not shutil.which("devbox-awake"):
        return skip("not a devbox (no devbox-awake)")
    code, _ = run("systemctl", "is-active", "devbox-idle-stop.timer")
    if code != 0:
        return warn(
            "timer inactive, the box won't stop itself",
            "sudo systemctl enable --now devbox-idle-stop.timer",
        )
    # Read directly: `devbox-awake status` tries to create the directory, and fails.
    leases = [
        f"{lease.name} {int(left // 60) + 1}m"
        for lease in Path("/run/devbox-awake.d").glob("*")
        if (left := int(lease.read_text()) - time.time()) > 0
    ]
    if leases:
        return ok(f"timer active, leases: {', '.join(leases)}")
    last_active = Path("/var/lib/devbox-last-active")
    if not last_active.exists():
        return ok("timer active, no leases")
    minutes = int(time.time() - int(last_active.read_text())) // 60
    reason = (
        f"timer active, no leases, last marked active {minutes}m ago (stops at 30m)"
    )
    return warn(reason, "sudo devbox-awake 2h") if minutes >= 20 else ok(reason)


def disk(mount: str) -> Result:
    if not Path(mount).is_dir():
        return skip("no such directory")
    usage = shutil.disk_usage(mount)
    free = usage.free / (usage.used + usage.free)
    reason = f"{usage.free / 2**30:.0f} GiB free ({free:.0%})"
    fix = f"du -xh --max-depth=2 {mount} | sort -h | tail"
    if free < 0.05:
        return fail(reason, fix)
    return warn(reason, fix) if free < 0.15 else ok(reason)


def memory() -> Result:
    lines = Path("/proc/meminfo").read_text().splitlines()
    kib = {line.split(":")[0]: int(line.split()[1]) for line in lines}
    available = kib["MemAvailable"] / kib["MemTotal"]
    reason = f"{kib['MemAvailable'] / 2**20:.1f} GiB available ({available:.0%})"
    fix = "ps aux --sort=-rss | head"
    if available < 0.05:
        return fail(reason, fix)
    return warn(reason, fix) if available < 0.15 else ok(reason)


def failure_hooks() -> Result:
    if not shutil.which("agent-failures"):
        return skip("agent-failures not installed")
    code, _ = run("agent-failures", "install", "--check")
    if code == 0:
        return ok("Claude hooks installed")
    return fail("Claude hooks missing", "agent-failures install")


CHECKS: list[tuple[str, Callable[[], Result]]] = [
    ("git", partial(tool, "git", "sudo apt install git")),
    ("nu", partial(tool, "nu", "brew install nushell")),
    ("uv", partial(tool, "uv", "brew install uv")),
    ("node", partial(tool, "node", "fnm install --lts")),
    ("pnpm", partial(tool, "pnpm", "npm install -g pnpm")),
    # Installed isn't enough: AppArmor can stop bwrap creating its namespace.
    (
        "bubblewrap",
        partial(
            tool,
            "bwrap",
            "sudo apt install bubblewrap, then allow userns in AppArmor",
            ("--ro-bind", "/", "/", "/usr/bin/true"),
        ),
    ),
    ("claude", partial(tool, "claude", "reinstall Claude Code")),
    ("codex", partial(tool, "codex", "npm install -g @openai/codex")),
    ("opencode", partial(tool, "opencode", "brew install anomalyco/tap/opencode-v2")),
    ("browser", browser),
    ("gh auth", partial(sign_in, "gh", "gh auth login", "auth", "status")),
    ("aws identity", aws_identity),
    ("claude auth", claude_auth),
    ("codex auth", partial(sign_in, "codex", "codex login", "login", "status")),
    (
        "1password",
        partial(sign_in, "dev-op", "check ~/.config/dev-op/token", "vault", "list"),
    ),
    ("orca serve", orca_serve),
    ("idle stop", idle_stop),
    ("disk /", partial(disk, "/")),
    ("disk /workspace", partial(disk, "/workspace")),
    ("memory", memory),
    ("failure log", failure_hooks),
]


def run_checks(checks: list[tuple[str, Callable[[], Result]]]) -> dict[str, Result]:
    results: dict[str, Result] = {}

    def record(name: str, check: Callable[[], Result]) -> None:
        try:
            results[name] = check()
        except Exception as error:  # noqa: BLE001
            results[name] = fail(f"check crashed: {error!r}", __file__)

    # Daemon threads, so a hung check can't keep the process alive.
    threads = [
        threading.Thread(target=record, args=check, daemon=True) for check in checks
    ]
    for thread in threads:
        thread.start()
    deadline = time.monotonic() + CHECK_TIMEOUT
    for thread in threads:
        thread.join(max(0, deadline - time.monotonic()))
    hung = fail(f"no answer in {CHECK_TIMEOUT}s", __file__)
    return {name: results.get(name, hung) for name, _ in checks}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--mcp", action="append", default=[], metavar="NAME=URL")
    args = parser.parse_args()
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")

    results = run_checks(CHECKS + mcp_checks(args.mcp))

    if args.json:
        print(json.dumps({name: asdict(r) for name, r in results.items()}, indent=2))
    else:
        colors = {"ok": 32, "warn": 33, "fail": 31, "skip": 90}
        width = max(map(len, results))
        for name, result in results.items():
            status = f"{result.status:4}"
            if sys.stdout.isatty():
                status = f"\033[{colors[result.status]}m{status}\033[0m"
            fix = f"  -> {result.fix}" if result.fix else ""
            print(f"{status}  {name:{width}}  {result.reason}{fix}")
    return int(any(result.status == "fail" for result in results.values()))


if __name__ == "__main__":
    sys.exit(main())
