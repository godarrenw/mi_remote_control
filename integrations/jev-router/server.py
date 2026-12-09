"""Lightweight local HTTP server (127.0.0.1:18462) for jev-router."""
from __future__ import annotations

import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from card_indexer import index_state, load_cards_cache
from config import (
    CARDS_CACHE_PATH,
    DEFAULT_CONFIDENCE_THRESHOLD,
    DEFAULT_HOST,
    DEFAULT_PORT,
    OPENROUTER_API_KEY,
)
from decision_tree import route_query
from executor import execute_decision
from state_collector import collect_state
from trace_logger import append_trace


_STATE_LOCK = threading.Lock()
_CACHED_STATE: dict[str, Any] | None = None
_CACHED_STATE_AT: float = 0.0
_STATE_REFRESHING = False
_STATE_TTL_SECONDS = 15.0


def _refresh_state_bg() -> None:
    global _CACHED_STATE, _CACHED_STATE_AT, _STATE_REFRESHING
    try:
        fresh = collect_state()
        with _STATE_LOCK:
            _CACHED_STATE = fresh
            _CACHED_STATE_AT = time.monotonic()
    finally:
        with _STATE_LOCK:
            _STATE_REFRESHING = False


def get_cached_state(*, force: bool = False) -> dict[str, Any]:
    """Stale-while-revalidate Orca state cache so /route never blocks on CLI."""
    global _CACHED_STATE, _CACHED_STATE_AT, _STATE_REFRESHING
    now = time.monotonic()
    with _STATE_LOCK:
        if not force and _CACHED_STATE is not None:
            if (now - _CACHED_STATE_AT) >= _STATE_TTL_SECONDS and not _STATE_REFRESHING:
                _STATE_REFRESHING = True
                threading.Thread(target=_refresh_state_bg, daemon=True).start()
            return _CACHED_STATE
    fresh = collect_state()
    with _STATE_LOCK:
        _CACHED_STATE = fresh
        _CACHED_STATE_AT = time.monotonic()
        _STATE_REFRESHING = False
    return fresh


class RouterHandler(BaseHTTPRequestHandler):
    """HTTP handler exposing /health, /route, /inbox, /index."""

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        pass

    def _send_json(self, code: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0:
            return {}
        raw = self.rfile.read(length).decode("utf-8")
        return json.loads(raw) if raw.strip() else {}

    def do_GET(self) -> None:
        path = self.path.split("?")[0]
        if path == "/health":
            return self._send_json(
                200,
                {
                    "ok": True,
                    "service": "jev-router",
                    "port": DEFAULT_PORT,
                    "has_jev_key": bool(OPENROUTER_API_KEY),
                    "cards_cached": CARDS_CACHE_PATH.exists(),
                    "timestamp": int(time.time() * 1000),
                },
            )

        if path == "/inbox":
            try:
                state = collect_state()
                unread = [
                    {
                        "id": w["id"],
                        "displayName": w.get("displayName"),
                        "projectName": w.get("projectName"),
                        "workspaceStatus": w.get("workspaceStatus"),
                        "lastActivityAt": w.get("lastActivityAt"),
                    }
                    for w in state.get("worktrees", [])
                    if w.get("isUnread") or (w.get("workspaceStatus") or "").lower() in ("waiting", "blocked", "needs-input", "pending")
                ]
                return self._send_json(
                    200,
                    {
                        "ok": True,
                        "inbox": state.get("inbox", []),
                        "pending_worktrees": unread,
                        "bots": [
                            {"id": b["id"], "name": b["name"], "chats_count": len(b.get("chats", []))}
                            for b in state.get("bots", [])
                        ],
                        "collected_at": state.get("collected_at"),
                        "errors": state.get("errors", []),
                    },
                )
            except Exception as exc:
                return self._send_json(500, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})

        return self._send_json(404, {"ok": False, "error": "not found"})

    def do_POST(self) -> None:
        path = self.path.split("?")[0]
        try:
            req = self._read_json_body()
        except Exception as exc:
            return self._send_json(400, {"ok": False, "error": f"invalid JSON: {exc}"})

        if path == "/index":
            try:
                force = bool(req.get("force", False))
                state = collect_state()
                cards, stats = index_state(state, force=force)
                return self._send_json(
                    200,
                    {
                        "ok": True,
                        "stats": stats,
                        "card_count": len(cards),
                        "cache_path": str(CARDS_CACHE_PATH),
                    },
                )
            except Exception as exc:
                return self._send_json(500, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})

        if path == "/route":
            text = str(req.get("text") or "").strip()
            raw_threshold = req.get("threshold")
            threshold = float(raw_threshold) if raw_threshold is not None else DEFAULT_CONFIDENCE_THRESHOLD
            execute = bool(req.get("execute", False))
            confirm = bool(req.get("confirm", False))
            dry_run = bool(req.get("dry_run", False))
            refresh_index = bool(req.get("refresh_index", False))
            direct_target_id = str(req.get("target_id") or "").strip()
            direct_target_kind = str(req.get("target_kind") or "").strip()
            direct_label = str(req.get("label") or direct_target_id).strip()

            t0 = time.perf_counter()
            try:
                state = get_cached_state(force=refresh_index)
                if refresh_index or not CARDS_CACHE_PATH.exists():
                    cards, _ = index_state(state)
                else:
                    cards = load_cards_cache()

                if direct_target_id:
                    intent = "open_bot_chat" if direct_target_kind == "bot_chat" else "jump_worktree"
                    decision = {
                        "action": "execute",
                        "tier": 1,
                        "intent": intent,
                        "intent_confidence": 1.0,
                        "target_id": direct_target_id,
                        "target": {"id": direct_target_id, "kind": direct_target_kind or "worktree", "label": direct_label},
                        "confidence": 1.0,
                        "threshold": threshold,
                        "params": {},
                        "backend": "direct_candidate",
                    }
                else:
                    decision = route_query(text, state, cards, threshold=threshold)
                result: dict[str, Any] = {
                    "ok": True,
                    "decision": decision,
                    "latency_ms": round((time.perf_counter() - t0) * 1000.0, 1),
                }
                if execute or dry_run:
                    result["execution"] = execute_decision(
                        decision,
                        confirm=confirm,
                        dry_run=dry_run,
                    )
                append_trace(
                    query=text,
                    decision=decision,
                    execution=result.get("execution"),
                    state=state,
                    audio_path=str(req.get("audio_path") or ""),
                    frontmost_app=req.get("frontmost_app"),
                    duration_ms=result["latency_ms"],
                )
                return self._send_json(200, result)
            except Exception as exc:
                return self._send_json(500, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})

        return self._send_json(404, {"ok": False, "error": "not found"})


def run_server(host: str = DEFAULT_HOST, port: int = DEFAULT_PORT) -> None:
    threading.Thread(target=_refresh_state_bg, daemon=True).start()
    srv = ThreadingHTTPServer((host, port), RouterHandler)
    print(f"jev-router listening on http://{host}:{port}", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Run jev-router local HTTP server")
    parser.add_argument("--host", default=DEFAULT_HOST)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    ns = parser.parse_args()
    run_server(host=ns.host, port=ns.port)
