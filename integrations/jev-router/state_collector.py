"""Live state collector from Orca CLI and MiRemote inbox."""
from __future__ import annotations

import json
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any, Callable

from config import INBOX_JSONL_PATH, INBOX_JSON_PATH, ORCA_BIN

OrcaRunner = Callable[[list[str]], dict[str, Any]]


def default_orca_runner(args: list[str], timeout: int = 15) -> dict[str, Any]:
    """Execute an orca CLI command and return parsed JSON result."""
    cmd = [ORCA_BIN, *args]
    proc = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"orca {' '.join(args)} failed (rc={proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}"
        )
    data = json.loads(proc.stdout)
    if not data.get("ok", False):
        raise RuntimeError(f"orca {' '.join(args)} returned ok=false: {data}")
    return data.get("result") or {}


def _safe_run(runner: OrcaRunner, args: list[str]) -> tuple[dict[str, Any], str | None]:
    try:
        return runner(args), None
    except Exception as exc:
        return {}, f"{type(exc).__name__}: {exc}"


def read_miremote_inbox(
    inbox_json: Path = INBOX_JSON_PATH,
    inbox_jsonl: Path = INBOX_JSONL_PATH,
) -> list[dict[str, Any]]:
    """Read MiRemote inbox items if present on disk."""
    if inbox_json.exists():
        try:
            data = json.loads(inbox_json.read_text(encoding="utf-8"))
            if isinstance(data, list):
                return data
            if isinstance(data, dict):
                return data.get("items") or data.get("messages") or [data]
        except Exception:
            pass
    if inbox_jsonl.exists():
        items: list[dict[str, Any]] = []
        try:
            for line in inbox_jsonl.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if line:
                    items.append(json.loads(line))
        except Exception:
            pass
        return items
    return []


def collect_state(
    *,
    include_bot_chats: bool = True,
    include_terminals: bool = True,
    runner: OrcaRunner | None = None,
    inbox_json: Path = INBOX_JSON_PATH,
    inbox_jsonl: Path = INBOX_JSONL_PATH,
) -> dict[str, Any]:
    """Collect live Orca worktrees, projects, bots, chats, terminals, and MiRemote inbox."""
    run = runner or default_orca_runner
    errors: list[str] = []

    base_calls: dict[str, list[str]] = {
        "worktrees": ["worktree", "list", "--limit", "200", "--json"],
        "bots": ["bot", "list", "--json"],
        "projects": ["project", "list", "--json"],
    }
    if include_terminals:
        base_calls["terminals"] = ["terminal", "list", "--include-visual-layouts", "--limit", "100", "--json"]

    raw: dict[str, dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=4) as pool:
        futs = {pool.submit(_safe_run, run, args): key for key, args in base_calls.items()}
        for fut in as_completed(futs):
            key = futs[fut]
            res, err = fut.result()
            raw[key] = res
            if err:
                errors.append(f"{key}: {err}")

    raw_projects = raw.get("projects", {}).get("projects") or []
    projects = [
        {
            "id": p.get("id", ""),
            "displayName": p.get("displayName", ""),
            "kind": p.get("kind", ""),
            "updatedAt": p.get("updatedAt") or 0,
        }
        for p in raw_projects
        if p.get("id")
    ]
    project_name_map = {p["id"]: p["displayName"] for p in projects}

    raw_worktrees = raw.get("worktrees", {}).get("worktrees") or []
    worktrees = []
    for w in raw_worktrees:
        pid = w.get("projectId", "")
        worktrees.append(
            {
                "id": w.get("id", ""),
                "displayName": w.get("displayName", ""),
                "path": w.get("path", ""),
                "branch": w.get("branch", ""),
                "projectId": pid,
                "projectName": project_name_map.get(pid, ""),
                "comment": w.get("comment") or "",
                "isArchived": bool(w.get("isArchived", False)),
                "isUnread": bool(w.get("isUnread", False)),
                "isPinned": bool(w.get("isPinned", False)),
                "isMainWorktree": bool(w.get("isMainWorktree", False)),
                "workspaceStatus": w.get("workspaceStatus") or "",
                "lastActivityAt": w.get("lastActivityAt") or 0,
                "createdWithAgent": w.get("createdWithAgent") or "",
            }
        )

    raw_bots = raw.get("bots", {}).get("bots") or []
    bot_chats_map: dict[str, list[dict[str, Any]]] = {}
    if include_bot_chats and raw_bots:
        with ThreadPoolExecutor(max_workers=6) as pool:
            futs = {
                pool.submit(_safe_run, run, ["bot", "chats", "--bot", b["id"], "--json"]): b["id"]
                for b in raw_bots
                if b.get("id")
            }
            for fut in as_completed(futs):
                bot_id = futs[fut]
                res, err = fut.result()
                if err:
                    errors.append(f"bot_chats({bot_id}): {err}")
                chats = res.get("chats") or []
                bot_chats_map[bot_id] = [
                    {
                        "id": c.get("id", ""),
                        "title": c.get("title", ""),
                        "lastActivityAt": c.get("lastActivityAt") or 0,
                        "lastAsked": (c.get("lastAsked") or "")[:500],
                        "lastSaid": (c.get("lastSaid") or "")[:600],
                        "home": bool(c.get("home", False)),
                        "closed": bool(c.get("closed", False)),
                    }
                    for c in chats
                    if not c.get("closed", False)
                ]

    bots = []
    for b in raw_bots:
        bid = b.get("id", "")
        bots.append(
            {
                "id": bid,
                "name": b.get("name", ""),
                "agent": b.get("agent", ""),
                "paused": bool(b.get("paused", False)),
                "specialty": b.get("specialty") or "",
                "chats": bot_chats_map.get(bid, []),
            }
        )

    raw_term_res = raw.get("terminals", {})
    raw_terminals = raw_term_res.get("terminals") or []

    def _collect_tab_titles(node: Any, out: dict[str, str]) -> None:
        if isinstance(node, list):
            for item in node:
                _collect_tab_titles(item, out)
        elif isinstance(node, dict):
            if "root" in node:
                _collect_tab_titles(node["root"], out)
            for tab in node.get("tabs") or []:
                if isinstance(tab, dict):
                    tid = str(tab.get("tabId") or "")
                    title = str(tab.get("title") or "").strip()
                    if tid and title:
                        out[tid] = title
            for child in node.get("children") or []:
                _collect_tab_titles(child, out)

    tab_titles: dict[str, str] = {}
    _collect_tab_titles(raw_term_res.get("visualLayouts") or [], tab_titles)

    terminals = [
        {
            "handle": t.get("handle", ""),
            "worktreeId": t.get("worktreeId", ""),
            "worktreePath": t.get("worktreePath", ""),
            "branch": t.get("branch", ""),
            "tabId": t.get("tabId", ""),
            "inLayout": bool(t.get("tabId") and t.get("tabId") in tab_titles),
            "title": tab_titles.get(t.get("tabId", "")) or t.get("title", ""),
            "connected": bool(t.get("connected", False)),
            "writable": bool(t.get("writable", False)),
            "orphaned": bool(t.get("orphaned", False)),
            "lastOutputAt": t.get("lastOutputAt") or 0,
            "agentIdentity": t.get("agentIdentity") or "",
            "preview": (t.get("preview") or "")[-1200:],
        }
        for t in raw_terminals
        if t.get("handle")
    ]

    inbox = read_miremote_inbox(inbox_json=inbox_json, inbox_jsonl=inbox_jsonl)

    return {
        "collected_at": int(time.time() * 1000),
        "worktrees": worktrees,
        "projects": projects,
        "bots": bots,
        "terminals": terminals,
        "inbox": inbox,
        "errors": errors,
    }
