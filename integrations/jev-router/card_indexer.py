"""Semantic card indexer using DeepSeek (Magpie local gateway) with content-hash caching."""
from __future__ import annotations

import hashlib
import json
import re
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any, Callable

from config import CARDS_CACHE_PATH, call_deepseek, strip_json_fences

SummarizerFn = Callable[[dict[str, Any]], dict[str, Any]]


def compute_content_hash(item: dict[str, Any]) -> str:
    """Compute a deterministic hash of an item's stable descriptive fields."""
    kind = item.get("kind", "")
    if kind == "worktree":
        payload = {
            "kind": "worktree",
            "displayName": item.get("displayName", ""),
            "path": item.get("path", ""),
            "branch": item.get("branch", ""),
            "projectName": item.get("projectName", ""),
            "comment": item.get("comment", ""),
        }
    elif kind == "bot":
        payload = {
            "kind": "bot",
            "name": item.get("name", ""),
            "agent": item.get("agent", ""),
            "specialty": item.get("specialty", ""),
        }
    else:
        payload = {
            "kind": kind or "project",
            "displayName": item.get("displayName", ""),
            "repo_kind": item.get("repo_kind", ""),
        }
    raw = json.dumps(payload, sort_keys=True, ensure_ascii=False)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


def load_cards_cache(cache_path: Path = CARDS_CACHE_PATH) -> dict[str, dict[str, Any]]:
    """Load cached semantic cards from disk."""
    if not cache_path.exists():
        return {}
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and "cards" in data and isinstance(data["cards"], dict):
            return data["cards"]
        if isinstance(data, dict):
            return data
    except Exception:
        pass
    return {}


def save_cards_cache(cards: dict[str, dict[str, Any]], cache_path: Path = CARDS_CACHE_PATH) -> None:
    """Persist semantic cards cache atomically to disk."""
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cache_path.with_suffix(".tmp")
    payload = {
        "version": 1,
        "updated_at": int(time.time() * 1000),
        "cards": cards,
    }
    tmp_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp_path.replace(cache_path)


def _heuristic_card(item: dict[str, Any]) -> dict[str, Any]:
    """Fallback alias/summary generator when LLM is unavailable."""
    kind = item.get("kind", "worktree")
    aliases: list[str] = []
    for field in ("displayName", "name", "projectName", "branch", "agent"):
        val = (item.get(field) or "").strip()
        if not val:
            continue
        val = val.replace("refs/heads/", "")
        aliases.append(val)
        for token in re.split(r"[-_/:\s]+", val):
            if len(token) >= 2 and token not in aliases:
                aliases.append(token)
    path_val = (item.get("path") or "").strip()
    if path_val:
        leaf = Path(path_val).name
        if leaf and leaf not in aliases:
            aliases.append(leaf)
    summary = (
        item.get("comment")
        or item.get("specialty")
        or f"{kind}: {item.get('displayName') or item.get('name') or item.get('id')}"
    )
    return {
        "aliases": aliases[:8],
        "summary": str(summary).strip().splitlines()[0][:120],
    }


def _deepseek_summarize(item: dict[str, Any]) -> dict[str, Any]:
    """Ask local DeepSeek to generate Chinese business aliases and a 1-line summary."""
    kind = item.get("kind", "worktree")
    prompt = (
        "你是工作区索引助手。根据以下 Orca 对象信息，生成中文业务别名列表（aliases，3到8个简短关键词，包含中文俗称、项目缩写、英文关键词）"
        "以及一句话中文摘要（summary，不超过40字）。只输出 JSON 对象：{\"aliases\": [...], \"summary\": \"...\"}。\n\n"
        f"对象类型: {kind}\n"
        f"信息: {json.dumps(item, ensure_ascii=False)}"
    )
    raw = call_deepseek(
        [{"role": "user", "content": prompt}],
        temperature=0.0,
        json_mode=True,
        timeout=25,
    )
    parsed = json.loads(strip_json_fences(raw))
    aliases = parsed.get("aliases") or []
    if not isinstance(aliases, list):
        aliases = [str(aliases)]
    summary = str(parsed.get("summary") or "").strip()
    if not summary:
        summary = _heuristic_card(item)["summary"]
    return {
        "aliases": [str(a).strip() for a in aliases if str(a).strip()][:10],
        "summary": summary[:120],
    }


def _extract_indexable_items(state: dict[str, Any]) -> list[dict[str, Any]]:
    terms_by_wt: dict[str, list[dict[str, str]]] = {}
    for t in state.get("terminals", []):
        wid = t.get("worktreeId") or ""
        if not wid or wid == "global-floating-terminal":
            continue
        title = str(t.get("title") or t.get("name") or "").strip()
        agent = str(t.get("agentIdentity") or t.get("agent") or "").strip()
        preview = str(t.get("preview") or "").strip().splitlines()
        snippet = " / ".join(line.strip() for line in preview[-4:] if line.strip())[:220]
        terms_by_wt.setdefault(wid, []).append(
            {
                "title": title,
                "agent": agent,
                "snippet": snippet,
            }
        )

    items: list[dict[str, Any]] = []
    for w in state.get("worktrees", []):
        items.append(
            {
                "id": w["id"],
                "kind": "worktree",
                "displayName": w.get("displayName", ""),
                "path": w.get("path", ""),
                "branch": w.get("branch", ""),
                "projectName": w.get("projectName", ""),
                "comment": w.get("comment", ""),
                "terminals": terms_by_wt.get(w["id"], [])[:4],
            }
        )
    for p in state.get("projects", []):
        items.append(
            {
                "id": p["id"],
                "kind": "project",
                "displayName": p.get("displayName", ""),
                "repo_kind": p.get("kind", ""),
            }
        )
    for b in state.get("bots", []):
        items.append(
            {
                "id": b["id"],
                "kind": "bot",
                "name": b.get("name", ""),
                "agent": b.get("agent", ""),
                "specialty": b.get("specialty", ""),
            }
        )
    return items


def index_state(
    state: dict[str, Any],
    *,
    cache_path: Path = CARDS_CACHE_PATH,
    llm_fn: SummarizerFn | None = None,
    force: bool = False,
    max_workers: int = 6,
) -> tuple[dict[str, dict[str, Any]], dict[str, int]]:
    """Update semantic cards for changed/missing items and persist cache."""
    existing = load_cards_cache(cache_path)
    items = _extract_indexable_items(state)
    summarizer = llm_fn or _deepseek_summarize

    to_update: list[tuple[dict[str, Any], str]] = []
    cards: dict[str, dict[str, Any]] = dict(existing)
    stats = {"total": len(items), "cached": 0, "updated": 0, "fallback": 0}

    for item in items:
        item_id = item["id"]
        chash = compute_content_hash(item)
        cached_card = existing.get(item_id)
        if not force and cached_card and cached_card.get("content_hash") == chash:
            stats["cached"] += 1
            continue
        to_update.append((item, chash))

    if to_update:
        def _process(pair: tuple[dict[str, Any], str]) -> tuple[str, dict[str, Any], bool]:
            it, ch = pair
            used_fallback = False
            try:
                res = summarizer(it)
            except Exception:
                res = _heuristic_card(it)
                used_fallback = True
            return (
                it["id"],
                {
                    "id": it["id"],
                    "kind": it["kind"],
                    "content_hash": ch,
                    "aliases": res.get("aliases") or [],
                    "summary": res.get("summary") or "",
                    "updated_at": int(time.time() * 1000),
                },
                used_fallback,
            )

        with ThreadPoolExecutor(max_workers=max_workers) as pool:
            futs = [pool.submit(_process, pair) for pair in to_update]
            for fut in as_completed(futs):
                item_id, card, used_fb = fut.result()
                cards[item_id] = card
                if used_fb:
                    stats["fallback"] += 1
                else:
                    stats["updated"] += 1

    save_cards_cache(cards, cache_path)
    return cards, stats
