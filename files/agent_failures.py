#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# ///
"""One JSONL line per agent failure, and a summary of them.

Claude Code pushes failures through hooks (`hook`). Codex, OpenCode and Orca already
persist theirs, so `collect` (run by `summary`) pulls those from their files.
"""

import argparse
import json
import os
import re
import shlex
import sqlite3
import sys
from collections import Counter, defaultdict
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from pathlib import Path

HOME = Path.home()
LOG = Path(
    os.environ.get("AGENT_FAILURES_LOG")
    or HOME / ".local/state/agent-failures/failures.jsonl"
)
# Collectors ignore anything older, so turning this on doesn't import history.
COLLECT_SINCE = LOG.with_name("collect-since")
CLAUDE_SETTINGS = HOME / ".claude/settings.json"
CLAUDE_EVENTS = [
    "PostToolUseFailure",
    "PostToolBatch",
    "PermissionDenied",
    "StopFailure",
]
MESSAGE_LIMIT = 300
# Exit 1 from these means "no" or "they differ", not that something broke.
EXIT_1_IS_AN_ANSWER = {
    "grep",
    "egrep",
    "fgrep",
    "rg",
    "test",
    "[",
    "[[",
    "diff",
    "cmp",
    "pgrep",
}

SECRET_PATTERNS = [
    re.compile(pattern, re.IGNORECASE | re.DOTALL)
    for pattern in (
        r"-----BEGIN [A-Z ]*KEY-----.*?(-----END [A-Z ]*KEY-----|$)",
        r"\b(sk|pk|rk)[-_][A-Za-z0-9_-]{8,}",
        r"\b(gh[pousr]_|github_pat_|xox[abposr]-|glpat-|hf_|npm_)[A-Za-z0-9_-]{8,}",
        r"\b(AKIA|ASIA)[A-Z0-9]{12,}|\bAIza[A-Za-z0-9_-]{20,}",
        r"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_.-]+",
        r"\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}",
        r"(?<=://)[^/\s:@]*:[^/\s@]+(?=@)",
        # NAME_TOKEN=value, "password": "value", --api-key value
        (
            r"[\w-]*(token|secret|passw(or)?d|passwd|api[-_]?key|access[-_]?key"
            r"|private[-_]?key|authorization|credential|cookie)[\w-]*[\"']?"
            r"(\s*[=:]\s*|\s+(?=\S*\d))(\"[^\"]*\"|'[^']*'|[^\s,;&]+)"
        ),
    )
]
# Any other long run mixing letters and digits. Errs towards eating hashes and ids.
OPAQUE_STRING = re.compile(
    r"(?<![A-Za-z0-9+_=-])(?=[A-Za-z0-9+_=-]*\d)(?=[A-Za-z0-9+_=-]*[A-Za-z])"
    r"[A-Za-z0-9+_=-]{24,}"
)

# First match wins.
CATEGORIES = [
    (category, re.compile(pattern, re.IGNORECASE))
    for category, pattern in (
        ("sandbox", r"bwrap:|denied by sandbox"),
        (
            "permission_denied",
            (
                r"permission (to use .* |for this .*)?(has been |was )?denied:?"
                r"|needs approval|was blocked|want to (proceed|take this action)"
                r"|permission\.rejected|rejected\(|approval request failed"
            ),
        ),
        ("command_not_found", r"command not found|exit code:? 127\b"),
        ("missing_file", r"no such file|file (does not exist|not found)"),
        ("timeout", r"timed? ?out"),
        ("rate_limit", r"rate.?limit|overloaded|\b429\b|\b529\b"),
        ("auth", r"authentication|unauthorized|\b401\b|\b403\b"),
        ("model_unavailable", r"model.*(not (found|supported)|unavailable)"),
        ("network", r"could not resolve|connection (refused|reset)|network"),
        ("nonzero_exit", r"exit code:? [1-9]"),
    )
]

# Denied calls never reach PostToolUseFailure, only the batch's tool_response text.
CLAUDE_DENIAL = re.compile(
    r"^(Permission to use .{0,200} has been denied"
    r"|Permission for this (action|tool use) (was|has been) denied"
    r"|.{0,300}? needs approval\."
    r"|.{0,300}? was blocked\. For security"
    r"|The user doesn't want to (proceed|take this action))",
    re.DOTALL,
)


def redact(text: str) -> str:
    for pattern in [*SECRET_PATTERNS, OPAQUE_STRING]:
        text = pattern.sub("[redacted]", text)
    return text


def trim(message: str) -> str:
    """Keep the start (exit code) and the end (where errors usually are)."""
    message = " ".join(redact(message[-20_000:]).split())
    if len(message) <= MESSAGE_LIMIT:
        return message
    return f"{message[:80]} … {message[-(MESSAGE_LIMIT - 83) :]}"


def program_name(command: str | None) -> str | None:
    """The command's first word, never its arguments. None if that isn't clear."""
    words = shlex.shlex(command or "", posix=True)
    words.whitespace_split = True
    try:
        for word in words:
            if not re.match(r"\w+\+?=", word):
                name = Path(word).name
                plain = re.fullmatch(r"[\w.+-]{1,40}|\[\[?", name)
                return name if plain and redact(name) == name else None
            # `X=$(vault read y) cmd` splits inside the substitution
            if "$(" in word or "`" in word:
                return None
    except ValueError:
        pass
    return None


def categorize(message: str, program: str | None = None) -> str:
    category = next((name for name, p in CATEGORIES if p.search(message)), "other")
    answered_no = program in EXIT_1_IS_AN_ANSWER and re.match(r"Exit code 1\b", message)
    return "expected_exit" if answered_no and category != "sandbox" else category


def failure(
    agent: str,
    session: str,
    cwd: str,
    tool: str,
    message: str,
    *,
    call: str | None = None,
    time: datetime | None = None,
    category: str | None = None,
    command: str | None = None,
) -> dict:
    message = str(message)
    program = program_name(command)
    return {
        "time": (time or datetime.now(UTC)).astimezone(UTC).isoformat(),
        "agent": agent,
        "session": session,
        "cwd": cwd,
        "tool": tool,
        "program": program,
        "category": category or categorize(message, program),
        "message": trim(message),
        "call": call,
    }


def append(records: list[dict]) -> None:
    if not records:
        return
    LOG.parent.mkdir(parents=True, exist_ok=True)
    lines = "".join(json.dumps(r) + "\n" for r in records)
    fd = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, lines.encode())
    finally:
        os.close(fd)


def read_log() -> list[dict]:
    """Every logged failure once, even if two hooks or two collects both saw it."""
    if not LOG.exists():
        return []
    records = {}
    for number, line in enumerate(LOG.read_text(errors="replace").splitlines()):
        try:
            r = json.loads(line)
            records.setdefault(dedup_key(r) if r["call"] else number, r)
        except (ValueError, KeyError):
            continue
    return list(records.values())


def dedup_key(record: dict) -> tuple:
    return record["agent"], record["session"], record["call"]


# Claude Code


def claude_failures(event: dict) -> Iterator[dict]:
    session, cwd = event.get("session_id", ""), event.get("cwd", "")

    def record(tool: str, message: str, **extra) -> dict:
        return failure("claude", session, cwd, tool, message, **extra)

    def record_call(call: dict, message: str, **extra) -> dict:
        command = call.get("tool_input", {}).get("command")
        return record(
            call["tool_name"],
            message,
            call=call.get("tool_use_id"),
            command=command,
            **extra,
        )

    match event.get("hook_event_name"):
        case "PostToolUseFailure" if not event.get("is_interrupt"):
            yield record_call(event, event["error"])
        case "PermissionDenied":
            reason = event.get("reason", "")
            yield record_call(event, reason, category="permission_denied")
        case "PostToolBatch":
            for call in event.get("tool_calls", []):
                response = call.get("tool_response")
                if isinstance(response, str) and CLAUDE_DENIAL.match(response):
                    yield record_call(call, response, category="permission_denied")
        case "StopFailure":
            detail = event.get("error_details") or event.get("last_assistant_message")
            yield record("(turn)", f"{event.get('error')}: {detail}")


# Codex


def codex_homes() -> set[Path]:
    homes = [
        os.environ.get("CODEX_HOME"),
        HOME / ".codex",
        HOME / ".config/orca/codex-runtime-home/home",
    ]
    return {Path(h).resolve() for h in homes if h}


def codex_failures(since: datetime) -> Iterator[dict]:
    for home in codex_homes():
        for rollout in home.glob("sessions/**/rollout-*.jsonl"):
            if rollout.stat().st_mtime >= since.timestamp():
                yield from rollout_failures(rollout)


def rollout_failures(rollout: Path) -> Iterator[dict]:
    session, cwd = "", ""
    with rollout.open(errors="replace") as lines:
        for line in lines:
            try:
                entry = json.loads(line)
                payload = entry["payload"]
                if entry["type"] == "session_meta":
                    session, cwd = payload["id"], payload.get("cwd", "")
                    continue
                found = codex_error(payload)
                if found:
                    tool, message, call, command = found
                    time = datetime.fromisoformat(entry["timestamp"])
                    yield failure(
                        "codex",
                        session,
                        cwd,
                        tool,
                        message,
                        call=call,
                        time=time,
                        command=command,
                    )
            except (ValueError, KeyError, TypeError):
                continue


def codex_error(payload: dict) -> tuple[str, str, str, str | None] | None:
    """(tool, message, call id, shell command) if this rollout payload records a failure."""
    match payload.get("type"):
        case "item_completed":
            item = payload["item"]
            if item.get("status") not in ("failed", "declined"):
                return None
            if item["type"] == "CommandExecution":
                # Without an exit code it never ran; the script error below says why.
                if "exit_code" not in item:
                    return None
                output = item.get("aggregated_output", "")
                message = f"Exit code {item['exit_code']} {output}"
                # ["/bin/bash", "-lc", "<command>"]
                return "shell", message, item["id"], item["command"][-1]
            detail = item.get("error") or item.get("stderr") or item["status"]
            return item.get("tool") or item["type"], str(detail), item["id"], None
        case "custom_tool_call_output" if isinstance(payload["output"], list):
            texts = [part.get("text", "") for part in payload["output"]]
            if texts and texts[0].startswith("Script failed"):
                return "exec", " ".join(texts[1:]), payload["call_id"], None
        case "task_complete" if payload.get("error"):
            error = payload["error"]
            message = f"{error.get('codex_error_info')}: {error.get('message')}"
            return "(turn)", message, payload["turn_id"], None
    return None


# OpenCode


def query(database: Path, sql: str, *params: object) -> list[sqlite3.Row]:
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True, timeout=2)
    connection.row_factory = sqlite3.Row
    try:
        return connection.execute(sql, params).fetchall()
    finally:
        connection.close()


def opencode_failures(since: datetime) -> Iterator[dict]:
    databases = [
        HOME / ".local/share/opencode/opencode.db",
        *HOME.glob(".config/orca/managed-data-accounts/opencode/**/opencode.db"),
    ]
    for database in filter(Path.exists, databases):
        rows = query(
            database,
            """
            SELECT p.data, p.session_id, s.directory, p.time_updated AS ms,
                   p.message_id || ':' || p.ordinal AS call
            FROM session_part p JOIN session_v2 s ON s.id = p.session_id
            WHERE p.type = 'tool' AND p.time_updated >= ?1
            UNION ALL
            SELECT m.data, m.session_id, s.directory, m.time_updated, m.id
            FROM session_message m JOIN session_v2 s ON s.id = m.session_id
            WHERE m.type = 'idle' AND m.time_updated >= ?1
            """,
            since.timestamp() * 1000,
        )
        for row in rows:
            data = json.loads(row["data"])
            found = opencode_error(data)
            if found:
                tool, message = found
                yield failure(
                    "opencode",
                    row["session_id"],
                    row["directory"],
                    tool,
                    message,
                    call=row["call"],
                    time=datetime.fromtimestamp(row["ms"] / 1000, UTC),
                    command=data.get("state", {}).get("input", {}).get("command"),
                )


def opencode_error(data: dict) -> tuple[str, str] | None:
    """(tool, message) for a failed tool part or a failed turn."""
    if data.get("outcome") == "failed":
        error = data.get("error", {})
        return "(turn)", f"{error.get('type')}: {error.get('message')}"
    state = data.get("state", {})
    if state.get("status") == "error":
        error = state.get("error", {})
        return data["name"], f"{error.get('type')}: {error.get('message')}"
    exit_code = state.get("metadata", {}).get("exit")
    if exit_code:
        output = " ".join(c.get("text", "") for c in state.get("content", []))
        return data["name"], f"Exit code {exit_code} {output}"
    return None


# Orca


def orca_failures(since: datetime) -> Iterator[dict]:
    """Failed or retried dispatches and worker errors.

    A plain 'stopped' is someone ending a worker on purpose, so it is left out.
    """
    database = HOME / ".config/orca/orchestration.db"
    if not database.exists():
        return
    rows = query(
        database,
        """
        SELECT d.id, d.assignee_orca_session_id AS session, w.worktree_id AS worktree,
               d.status, d.failure_count, d.last_failure, d.termination_reason,
               d.retry_of_dispatch_id AS retry_of, w.last_error,
               coalesce(d.completed_at, d.created_at) AS time
        FROM dispatch_contexts d
        LEFT JOIN worker_dispatches w ON w.dispatch_id = d.id
        WHERE (d.status = 'failed' AND coalesce(d.last_failure, '') != 'stopped')
           OR d.failure_count > 0 OR d.retry_of_dispatch_id IS NOT NULL
           OR w.last_error IS NOT NULL
        """,
    )
    for row in rows:
        time = datetime.fromisoformat(row["time"])
        time = time if time.tzinfo else time.replace(tzinfo=UTC)
        if time < since:
            continue
        reason = (
            row["last_error"] or row["termination_reason"] or row["last_failure"] or ""
        )
        retried = row["retry_of"] is not None
        yield failure(
            "orca",
            row["session"] or "",
            row["worktree"] or "",
            "worker",
            f"{'retry' if retried else row['status']}: {reason}",
            call=f"{row['id']}:{row['status']}",
            time=time,
            category="worker_retry" if retried else "worker_failed",
        )


# Commands


def collect_since() -> datetime:
    if not COLLECT_SINCE.exists():
        COLLECT_SINCE.parent.mkdir(parents=True, exist_ok=True)
        COLLECT_SINCE.write_text(datetime.now(UTC).isoformat())
    return datetime.fromisoformat(COLLECT_SINCE.read_text().strip())


def collect() -> None:
    since = collect_since()
    seen = {dedup_key(r) for r in read_log()}
    for source in (codex_failures, opencode_failures, orca_failures):
        # These formats are internal to each tool, so one changing shouldn't hide the rest.
        try:
            new = [r for r in source(since) if dedup_key(r) not in seen]
            append(new)
        except Exception as error:  # noqa: BLE001
            print(f"warning: {source.__name__}: {error}", file=sys.stderr)


def summarize(records: list[dict], days: int, examples: int) -> str:
    cutoff = datetime.now(UTC) - timedelta(days=days)
    recent = [r for r in records if datetime.fromisoformat(r["time"]) >= cutoff]
    agents = Counter(r["agent"] for r in recent)
    lines = [f"{len(recent)} failures in the last {days} days"]
    if not recent:
        return lines[0]
    lines.append("  " + ", ".join(f"{a} {n}" for a, n in agents.most_common()))

    groups = defaultdict(list)
    for r in recent:
        groups[r["category"], r["tool"]].append(r)
    ordered = sorted(
        groups.items(), key=lambda g: (g[0][0] == "expected_exit", -len(g[1]))
    )
    for (category, tool), group in ordered:
        lines.append(f"\n{len(group):>4}  {category} / {tool}")
        # keyed by message so repeats don't fill the examples; newest first
        distinct = {
            (r.get("program"), r["message"]): r
            for r in sorted(group, key=lambda r: r["time"])
        }
        for r in sorted(distinct.values(), key=lambda r: r["time"], reverse=True)[
            :examples
        ]:
            program = f"{r['program']}: " if r.get("program") else ""
            lines.append(f"      [{r['agent']} {r['cwd']}] {program}{r['message']}")
    return "\n".join(lines)


def install(settings: Path, check: bool) -> int:
    """Add our hooks beside whatever Orca and others already put in settings.json."""
    config = json.loads(settings.read_text()) if settings.exists() else {}
    command = f"{shlex.quote(str(Path(sys.argv[0]).absolute()))} hook || true"
    hooks = config.setdefault("hooks", {})
    missing = [
        event
        for event in CLAUDE_EVENTS
        if command
        not in [h.get("command") for g in hooks.get(event, []) for h in g["hooks"]]
    ]
    if check:
        return 1 if missing else 0
    for event in missing:
        entry = {"type": "command", "command": command, "timeout": 10}
        hooks.setdefault(event, []).append({"hooks": [entry]})
    settings.parent.mkdir(parents=True, exist_ok=True)
    temporary = settings.with_suffix(".tmp")
    temporary.write_text(json.dumps(config, indent=2) + "\n")
    temporary.replace(settings)
    collect_since()
    print(f"added {len(missing)} hooks to {settings}")
    return 0


def run_hook() -> None:
    try:
        append(list(claude_failures(json.load(sys.stdin))))
    except BaseException:  # noqa: BLE001, S110 (never fail the agent's tool call)
        pass


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("hook", help="record a Claude Code hook event from stdin")
    commands.add_parser("collect", help="pull Codex, OpenCode and Orca failures")
    summary = commands.add_parser("summary", help="collect, then count failures")
    summary.add_argument("--days", type=int, default=7)
    summary.add_argument("--examples", type=int, default=3)
    installer = commands.add_parser("install", help="add the Claude Code hooks")
    installer.add_argument("--settings", type=Path, default=CLAUDE_SETTINGS)
    installer.add_argument("--check", action="store_true")
    args = parser.parse_args()

    match args.command:
        case "hook":
            run_hook()
        case "collect":
            collect()
        case "summary":
            collect()
            print(summarize(read_log(), args.days, args.examples))
        case "install":
            return install(args.settings, args.check)
    return 0


if __name__ == "__main__":
    sys.exit(main())
