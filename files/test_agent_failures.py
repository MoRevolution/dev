import json
import sqlite3
from datetime import UTC, datetime

import agent_failures as af
import pytest


@pytest.mark.parametrize(
    "secret",
    [
        "sk-ant-api03-abcdefgh12345678",
        "ghp_abcdefghij1234567890",
        "AKIAIOSFODNN7EXAMPLE",
        "eyJhbGciOiJI.eyJzdWIiOiIx.c2lnbmF0dXJl",
        "Authorization: Bearer abc123def456",
        "DB_PASSWORD=hunter2",
        '"api_key": "letmein"',
        "--token 9f8e7d6c",
        "https://motti:hunter2@example.com/repo.git",
        "wJalrXUtnFEMI7MDENGbPxRfiCYzq9",
    ],
)
def test_redact_removes_secrets(secret):
    cleaned = af.redact(f"request failed: {secret} rejected")
    leaked = ["abcdefgh", "IOSFODNN", "eyJ", "abc123", "hunter2", "letmein"]
    assert not any(part in cleaned for part in [*leaked, "9f8e", "wJalr"]), cleaned


def test_redact_keeps_ordinary_errors():
    message = "Exit code 2 ls: cannot access '/tmp/x': No such file or directory"
    assert af.redact(message) == message


@pytest.mark.parametrize(
    "message, category",
    [
        ("Exit code 1 ! [rejected] main -> main (fetch first)", "nonzero_exit"),
        ("Exit code 127 zsh: command not found: foo", "command_not_found"),
        (
            'exec_command failed: Rejected("approval request failed")',
            "permission_denied",
        ),
        ("permission.rejected: Permission denied: shell", "permission_denied"),
        ("Exit code 1 bwrap: loopback: Operation not permitted", "sandbox"),
    ],
)
def test_categorize(message, category):
    assert af.categorize(message) == category


@pytest.mark.parametrize(
    "command, program, category",
    [
        ("grep -r needle .", "grep", "expected_exit"),
        ("LANG=C /usr/bin/test -f x", "test", "expected_exit"),
        ("make build --token abc", "make", "nonzero_exit"),
        ('PASSWORD="two words" psql', "psql", "nonzero_exit"),
        ("KEY=$(vault read prod) deploy", None, "nonzero_exit"),
        ("'unterminated", None, "nonzero_exit"),
    ],
)
def test_program_name_and_ordinary_exits(command, program, category):
    record = af.failure("claude", "s", "/w", "Bash", "Exit code 1", command=command)
    assert (record["program"], record["category"]) == (program, category)


def test_opencode_reads_failed_tools_and_turns(tmp_path, monkeypatch):
    database = tmp_path / ".local/share/opencode/opencode.db"
    database.parent.mkdir(parents=True)
    exited = {"status": "completed", "metadata": {"exit": 2}, "content": []}
    parts = [
        {"name": "shell", "state": exited},
        {"name": "shell", "state": {"status": "completed", "metadata": {"exit": 0}}},
    ]
    turn = {"outcome": "failed", "error": {"type": "provider", "message": "down"}}
    with sqlite3.connect(database) as db:
        db.execute("CREATE TABLE session_v2 (id, directory)")
        db.execute(
            "CREATE TABLE session_part"
            " (message_id, ordinal, session_id, type, data, time_updated)"
        )
        db.execute(
            "CREATE TABLE session_message (id, session_id, type, data, time_updated)"
        )
        db.execute("INSERT INTO session_v2 VALUES ('s', '/work')")
        db.executemany(
            "INSERT INTO session_part VALUES ('m', ?, 's', 'tool', ?, 2e12)",
            enumerate(map(json.dumps, parts)),
        )
        db.execute(
            "INSERT INTO session_message VALUES ('i', 's', 'idle', ?, 2e12)",
            [json.dumps(turn)],
        )
    monkeypatch.setattr(af, "HOME", tmp_path)
    found = af.opencode_failures(datetime(2000, 1, 1, tzinfo=UTC))
    assert sorted(r["tool"] for r in found) == ["(turn)", "shell"]


def test_orca_keeps_failures_and_retries_but_not_stops(tmp_path, monkeypatch):
    database = tmp_path / ".config/orca/orchestration.db"
    database.parent.mkdir(parents=True)
    with sqlite3.connect(database) as db:
        db.execute(
            "CREATE TABLE dispatch_contexts (id, assignee_orca_session_id, status,"
            " failure_count, last_failure, termination_reason, retry_of_dispatch_id,"
            " completed_at, created_at)"
        )
        db.execute(
            "CREATE TABLE worker_dispatches (dispatch_id, worktree_id, last_error)"
        )
        now = datetime.now(UTC).isoformat()
        db.executemany(
            "INSERT INTO dispatch_contexts VALUES (?,?,?,?,?,?,?,?,?)",
            [
                ("stop", "s1", "failed", 0, "stopped", None, None, now, now),
                ("crash", "s2", "failed", 1, "process exited", None, None, now, now),
                ("again", "s3", "completed", 0, None, None, "crash", now, now),
            ],
        )
    monkeypatch.setattr(af, "HOME", tmp_path)
    found = af.orca_failures(datetime(2000, 1, 1, tzinfo=UTC))
    assert sorted(r["category"] for r in found) == ["worker_failed", "worker_retry"]


def test_install_keeps_existing_hooks_and_is_idempotent(tmp_path, monkeypatch):
    monkeypatch.setattr(af, "COLLECT_SINCE", tmp_path / "since")
    settings = tmp_path / "settings.json"
    other = {"hooks": [{"type": "command", "command": "orca"}]}
    settings.write_text(json.dumps({"hooks": {"StopFailure": [other]}}))
    assert af.install(settings, check=True) == 1
    af.install(settings, check=False)
    af.install(settings, check=False)
    hooks = json.loads(settings.read_text())["hooks"]
    assert len(hooks["StopFailure"]) == 2 and len(hooks["PostToolBatch"]) == 1
    assert af.install(settings, check=True) == 0
