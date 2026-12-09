"""Trace-driven episodic feedback memory & dynamic active entity glossary.

Automatically mines disambiguation clicks (`direct_candidate`) and quick user
re-prompts from `jev_traces.jsonl` so the router improves from usage without
requiring manual regex patching.
"""
from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

from config import MIREMOTE_DIR

DEFAULT_TRACES_PATH = MIREMOTE_DIR / "jev_traces.jsonl"

_CACHE_KEY: tuple[str, int, int] | None = None
_CACHE_EXAMPLES: list[dict[str, str]] = []


def _bigrams(text: str) -> set[str]:
    s = re.sub(r"\s+", "", (text or "").lower())
    if len(s) < 2:
        return {s} if s else set()
    return {s[i : i + 2] for i in range(len(s) - 1)}


def mine_correction_examples(
    traces_path: Path = DEFAULT_TRACES_PATH,
    *,
    max_gap_ms: int = 120_000,
) -> list[dict[str, str]]:
    """Extract (ambiguous/failed query -> user-confirmed target) pairs from jev_traces.jsonl."""
    global _CACHE_KEY, _CACHE_EXAMPLES
    if not traces_path.exists():
        return []
    try:
        st = traces_path.stat()
        key = (str(traces_path), st.st_mtime_ns, st.st_size)
        if _CACHE_KEY == key:
            return _CACHE_EXAMPLES
        rows: list[dict[str, Any]] = []
        for line in traces_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except Exception:
                continue
    except OSError:
        return []

    examples: list[dict[str, str]] = []
    seen_queries: dict[str, dict[str, str]] = {}
    for i in range(len(rows) - 1):
        cur = rows[i]
        nxt = rows[i + 1]
        q_cur = str(cur.get("query") or "").strip()
        if len(q_cur) < 2:
            continue

        dec_cur = cur.get("decision") or {}
        ex_cur = cur.get("execution") or {}
        was_ambiguous_or_failed = (
            dec_cur.get("action") == "disambiguate"
            or ex_cur.get("ok") is False
        )
        if not was_ambiguous_or_failed:
            continue

        ts_cur = int(cur.get("ts") or 0)
        ts_nxt = int(nxt.get("ts") or 0)
        if ts_cur > 0 and ts_nxt > 0 and (ts_nxt - ts_cur) > max_gap_ms:
            continue

        dec_nxt = nxt.get("decision") or {}
        ex_nxt = nxt.get("execution") or {}
        is_confirmed = (
            dec_nxt.get("backend") == "direct_candidate"
            or (dec_nxt.get("action") == "execute" and ex_nxt.get("ok") is True)
        )
        if not is_confirmed:
            continue

        target = dec_nxt.get("target") or {}
        tid = str(dec_nxt.get("target_id") or target.get("id") or "").strip()
        label = str(target.get("label") or "").strip()
        kind = str(target.get("kind") or "").strip()
        if not tid or not label:
            continue

        entry = {
            "query": q_cur,
            "target_id": tid,
            "target_kind": kind,
            "target_label": label,
        }
        seen_queries[q_cur.lower()] = entry

    examples = list(seen_queries.values())
    _CACHE_KEY = key
    _CACHE_EXAMPLES = examples
    return examples


def retrieve_few_shot_examples(
    query: str,
    *,
    valid_ids: set[str] | None = None,
    traces_path: Path = DEFAULT_TRACES_PATH,
    limit: int = 5,
) -> list[dict[str, str]]:
    """Retrieve top-k historical user corrections relevant to the incoming query."""
    examples = mine_correction_examples(traces_path)
    if not examples:
        return []
    q_bg = _bigrams(query)
    if not q_bg:
        return []

    scored: list[tuple[float, dict[str, str]]] = []
    for ex in examples:
        if valid_ids is not None and ex["target_id"] not in valid_ids:
            continue
        ex_bg = _bigrams(ex["query"])
        if not ex_bg:
            continue
        overlap = len(q_bg & ex_bg) / max(1, len(q_bg | ex_bg))
        if overlap > 0.05:
            scored.append((overlap, ex))
    scored.sort(key=lambda x: x[0], reverse=True)
    return [ex for _, ex in scored[:limit]]


def build_active_glossary(state: dict[str, Any], cards: dict[str, dict[str, Any]]) -> list[str]:
    """Collect active entity names, tab titles, bot names, and aliases for LLM ASR repair."""
    terms: list[str] = []
    seen: set[str] = set()

    def _add(val: str) -> None:
        s = (val or "").strip()
        if not s or len(s) < 2:
            return
        k = s.lower()
        if k not in seen:
            seen.add(k)
            terms.append(s)

    for t in state.get("terminals", []):
        if not t.get("orphaned") and t.get("inLayout", True):
            _add(str(t.get("title") or ""))
    for w in state.get("worktrees", []):
        if not w.get("isArchived"):
            _add(str(w.get("displayName") or ""))
            _add(str(w.get("projectName") or ""))
            for a in (cards.get(w.get("id", ""), {}).get("aliases") or [])[:4]:
                _add(str(a))
    for b in state.get("bots", []):
        _add(str(b.get("name") or ""))
        for a in (cards.get(b.get("id", ""), {}).get("aliases") or [])[:4]:
            _add(str(a))
    return terms[:40]
