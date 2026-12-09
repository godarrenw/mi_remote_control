"""Append-only JSONL trace logger for post-hoc voice/decision/execution replay."""
from __future__ import annotations

import json
import subprocess
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from config import CARDS_CACHE_PATH

MIREMOTE_SUPPORT_DIR = CARDS_CACHE_PATH.parent
TRACES_PATH = MIREMOTE_SUPPORT_DIR / "jev_traces.jsonl"
RECORDINGS_DIR = MIREMOTE_SUPPORT_DIR / "jev_recordings"
_LOCK = threading.Lock()


def get_frontmost_app() -> str:
    """Best-effort fast lookup of the current frontmost macOS application."""
    try:
        proc = subprocess.run(
            [
                "osascript",
                "-e",
                'tell application "System Events" to get name of first application process whose frontmost is true',
            ],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        return proc.stdout.strip() if proc.returncode == 0 else ""
    except Exception:
        return ""


def summarize_state(state: dict[str, Any]) -> dict[str, Any]:
    """Compact snapshot of Orca & Inbox context at the time of the request."""
    worktrees = state.get("worktrees", [])
    pending_wt = [
        {
            "id": w.get("id"),
            "name": w.get("displayName"),
            "status": w.get("workspaceStatus"),
            "unread": bool(w.get("isUnread")),
        }
        for w in worktrees
        if w.get("isUnread")
        or (w.get("workspaceStatus") or "").lower() in ("waiting", "blocked", "needs-input", "pending")
    ]
    return {
        "worktrees_total": len(worktrees),
        "projects_total": len(state.get("projects", [])),
        "bots_total": len(state.get("bots", [])),
        "terminals_total": len(state.get("terminals", [])),
        "inbox_count": len(state.get("inbox", [])),
        "pending_worktrees": pending_wt[:10],
    }


def append_trace(
    *,
    query: str,
    decision: dict[str, Any],
    execution: dict[str, Any] | None = None,
    state: dict[str, Any] | None = None,
    audio_path: str = "",
    frontmost_app: str | None = None,
    duration_ms: float | None = None,
    trace_path: Path = TRACES_PATH,
) -> dict[str, Any]:
    """Append one complete request/context/decision/execution trace line to JSONL."""
    now = datetime.now(timezone.utc).astimezone()
    record: dict[str, Any] = {
        "ts": int(time.time() * 1000),
        "iso_time": now.isoformat(timespec="seconds"),
        "query": query,
        "audio_path": audio_path,
        "frontmost_app": frontmost_app if frontmost_app is not None else get_frontmost_app(),
        "state_summary": summarize_state(state or {}),
        "decision": decision,
        "execution": execution,
        "duration_ms": round(duration_ms, 2) if duration_ms is not None else None,
    }
    line = json.dumps(record, ensure_ascii=False)
    with _LOCK:
        trace_path.parent.mkdir(parents=True, exist_ok=True)
        with trace_path.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    return record


def read_traces(limit: int = 20, trace_path: Path = TRACES_PATH) -> list[dict[str, Any]]:
    """Read the most recent `limit` trace records."""
    if not trace_path.exists():
        return []
    lines = trace_path.read_text(encoding="utf-8").splitlines()
    out: list[dict[str, Any]] = []
    for line in lines[-limit:]:
        line = line.strip()
        if not line:
            continue
        try:
            out.append(json.loads(line))
        except Exception:
            continue
    return out
