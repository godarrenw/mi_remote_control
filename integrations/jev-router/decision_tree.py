"""MECE 5-tier JEV + Magpie hybrid decision-tree router with parallel fan-out probes."""
from __future__ import annotations

import json
import re
import time
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Callable

from config import (
    DEFAULT_CONFIDENCE_THRESHOLD,
    JEV_MODEL,
    JEV_PROXY,
    JEV_URL,
    OPENROUTER_API_KEY,
    PIKA_BOT_ID,
    PIKA_BOT_NAME,
    call_magpie_chain,
    post_json,
    strip_json_fences,
)

ORCA_INTENTS: dict[str, str] = {
    "jump_pending": "跳转到等待回复、阻塞或有未读消息的工作区或任务",
    "jump_recent_done": "跳转到最近刚完成或空闲的工作区或任务",
    "jump_worktree": "跳转到指定名称、项目、分支或业务主题的工作区",
    "open_bot_chat": "打开或切换到某个 Bot 助手或其对话",
    "create_worktree_or_agent": "新建工作区，或在已有工作区中启动新的 Agent 任务",
    "send_to_agent": "向正在运行的 Agent 或终端发送指令或文本",
    "open_changed_files": "在指定工作区中打开 Git 修改过的文件或 Diff",
}

DOMAINS: dict[str, str] = {
    "orca_action": "Orca 工作区、项目、Bot 对话、终端或 Agent 操作（含查看之前在某个工作区/终端做过的配置、调试或讨论，如'昨天配置 VPN 的界面'、'刚才讨论 Issue 的窗口'）",
    "macos_desktop": "macOS 桌面或本地应用控制（仅当明确要操作外部桌面 App，如打开微信/浏览器/系统设置、调音量、分屏、快捷键等）",
    "pika_complex": "复杂、跨项目、多 Agent 协同、或无法明确归类的模糊/长链路任务（转交总控机器人 pika）",
}

INTENTS: dict[str, str] = {
    **ORCA_INTENTS,
    "computer_fallback": DOMAINS["macos_desktop"],
    "escalate_pika": DOMAINS["pika_complex"],
}

CONFIDENCE_LEVELS = [
    "完全不匹配或无法判断",
    "较不确定，存在多个模糊候选",
    "中等把握，可能需要确认",
    "较确定，基本匹配用户意图",
    "非常确定，唯一或高度匹配",
]

JevCaller = Callable[[Any, dict[str, Any]], dict[str, Any]]
DeepSeekCaller = Callable[[list[dict[str, str]], bool], str]


def default_jev_caller(state: Any, questions: dict[str, Any]) -> dict[str, Any]:
    """Call OpenRouter Alpha JEV Decisions API."""
    if not OPENROUTER_API_KEY:
        raise RuntimeError("OPENROUTER_API_KEY is not configured")
    payload = {"model": JEV_MODEL, "state": state, "questions": questions}
    out, _ = post_json(
        JEV_URL,
        payload,
        headers={"Authorization": f"Bearer {OPENROUTER_API_KEY}"},
        proxy=JEV_PROXY or None,
        timeout=30,
    )
    return out.get("answers") or {}


def _call_llm_json(
    messages: list[dict[str, str]],
    *,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> tuple[str, str]:
    """Call injected ds_caller or Magpie fallback chain (OpenCode -> Gemini -> DeepSeek)."""
    if ds_caller is not None:
        return ds_caller(messages, True), "deepseek_fallback"
    raw, model_used = call_magpie_chain(
        messages,
        model_chain=model_chain,
        temperature=0.0,
        json_mode=True,
        timeout=25,
    )
    return raw, f"magpie:{model_used}"


def _ask_decisions(
    state: Any,
    questions: dict[str, Any],
    *,
    jev_caller: JevCaller | None = None,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> tuple[dict[str, Any], str]:
    """Use injected jev_caller (tests) or Magpie local chain (OpenCode/Gemini Decision 1 -> DeepSeek) for sub-second speed."""
    if jev_caller is not None:
        try:
            answers = jev_caller(state, questions)
            if answers:
                return answers, "jev"
        except Exception:
            pass

    lines = [
        "你是一个高精度判决器。只输出一个合法 JSON 对象，不要解释，不要 markdown 代码块。",
        "",
        "需要回答的字段：",
    ]
    for key, q in questions.items():
        qtype = q["type"]
        instr = q["instructions"]
        crit = q.get("criteria")
        if qtype == "choice":
            opts = " | ".join(f'"{k}"({v})' for k, v in crit.items())
            lines.append(f"- {key}: 从以下选项 ID 中精确选一个：{opts}。问题：{instr}")
            lines.append(f"- {key}_conf: 0.0 到 1.0 的小数，表示你对 {key} 判断的置信度")
        elif qtype == "score":
            levels = "；".join(f"{i}={v}" for i, v in enumerate(crit))
            lines.append(f"- {key}: 整数档位（{levels}）。问题：{instr}")
            lines.append(f"- {key}_conf: 0.0 到 1.0 的小数，表示你对 {key} 判断的置信度")

    lines.extend(
        [
            "",
            "待判断上下文：",
            state if isinstance(state, str) else json.dumps(state, ensure_ascii=False),
        ]
    )
    raw, backend = _call_llm_json(
        [{"role": "user", "content": "\n".join(lines)}],
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    parsed = json.loads(strip_json_fences(raw))

    answers: dict[str, Any] = {}
    for key, q in questions.items():
        qtype = q["type"]
        if qtype == "choice":
            val = parsed.get(key)
            conf_raw = parsed.get(f"{key}_conf")
            if val in q["criteria"]:
                conf = float(conf_raw) if isinstance(conf_raw, (int, float)) else 0.75
                conf = max(0.0, min(1.0, conf))
                probs = {k: 0.0 for k in q["criteria"]}
                probs[val] = round(conf, 4)
                rest = (1.0 - conf) / max(1, len(probs) - 1)
                for k in probs:
                    if k != val:
                        probs[k] = round(rest, 4)
                answers[key] = {
                    "type": "choice",
                    "choice": val,
                    "probabilities": probs,
                    "confidence": conf,
                }
        elif qtype == "score":
            val = parsed.get(key)
            conf_raw = parsed.get(f"{key}_conf")
            if isinstance(val, (int, float)):
                answers[key] = {
                    "type": "score",
                    "score": float(val),
                    "confidence": float(conf_raw) if isinstance(conf_raw, (int, float)) else None,
                }
    return answers, backend


def _keyword_score(query: str, text_parts: list[str]) -> int:
    q = query.lower().strip()
    if not q:
        return 0
    joined = " ".join(p.lower() for p in text_parts if p)
    score = 0
    if q in joined:
        score += 10
    for tok in q.replace("，", " ").replace(",", " ").split():
        if len(tok) >= 2 and tok in joined:
            score += 3
    if len(q) >= 2:
        for i in range(len(q) - 1):
            bg = q[i : i + 2]
            if bg in joined:
                score += 1
    return score


def _format_candidate_desc(
    label: str,
    kind: str,
    aliases: list[str],
    summary: str,
    extra: str = "",
) -> str:
    alias_str = ",".join(aliases[:5]) if aliases else ""
    parts = [f"[{kind}] {label}"]
    if alias_str:
        parts.append(f"别名:{alias_str}")
    if summary:
        parts.append(summary)
    if extra:
        parts.append(extra)
    return " | ".join(parts)[:700]


def Path_name(p: str) -> str:
    if not p:
        return "global"
    return p.rstrip("/").rsplit("/", 1)[-1] or p


def _format_relative_time(ts_ms: Any) -> str:
    """Format epoch milliseconds into concise Chinese relative time."""
    try:
        ms = int(ts_ms or 0)
    except (TypeError, ValueError):
        return ""
    if ms <= 0:
        return ""
    diff = max(0, int(time.time() - ms / 1000.0))
    if diff < 60:
        return "刚刚"
    if diff < 3600:
        return f"{diff // 60}分钟前"
    if diff < 86400:
        return f"{diff // 3600}小时前"
    return f"{diff // 86400}天前"


def _worktree_status_label(w: dict[str, Any]) -> str:
    status = (w.get("workspaceStatus") or "").lower()
    if status in ("waiting", "blocked", "needs-input", "pending"):
        return "等审批"
    if w.get("isUnread"):
        return "未读"
    if w.get("isArchived"):
        return "沉睡"
    if status in ("in-progress", "working"):
        return "运行中"
    if status in ("done", "completed", "finished", "idle"):
        return "已完成"
    return status or "活跃"


def prune_candidates(
    intent: str,
    state: dict[str, Any],
    cards: dict[str, dict[str, Any]],
    query: str = "",
    limit: int = 25,
) -> list[dict[str, Any]]:
    """Layer 2: Deterministic rule-based candidate pruning by state & recency."""
    if intent in ("computer_fallback", "escalate_pika"):
        return []

    worktrees = state.get("worktrees", [])
    projects = state.get("projects", [])
    bots = state.get("bots", [])
    terminals = state.get("terminals", [])

    candidates: list[dict[str, Any]] = []

    if intent in ("jump_pending", "jump_recent_done", "jump_worktree", "open_changed_files"):
        term_snippets_by_wt: dict[str, list[str]] = {}
        for t in terminals:
            twid = t.get("worktreeId") or ""
            if twid:
                prev = str(t.get("preview") or "")[-220:]
                term_snippets_by_wt.setdefault(twid, []).append(
                    f"{t.get('title', '')} {t.get('agentIdentity', '')} {prev}"
                )
        for w in worktrees:
            wid = w["id"]
            card = cards.get(wid, {})
            aliases = card.get("aliases") or []
            summary = card.get("summary") or w.get("comment") or ""
            term_texts = term_snippets_by_wt.get(wid, [])
            status = (w.get("workspaceStatus") or "").lower()
            is_unread = bool(w.get("isUnread", False))
            is_archived = bool(w.get("isArchived", False))
            is_pinned = bool(w.get("isPinned", False))
            last_act = int(w.get("lastActivityAt") or 0)
            label = w.get("displayName") or w.get("projectName") or wid
            if w.get("projectName") and w["projectName"] != label:
                label = f"{w['projectName']}/{label}"

            if intent == "open_changed_files" and is_archived:
                continue

            pending_statuses = {"waiting", "blocked", "needs-input", "pending", "unread"}
            done_statuses = {"done", "completed", "finished", "idle"}

            now_ms = int(time.time() * 1000)
            age_hours = (now_ms - last_act) / 3_600_000.0 if last_act > 0 else 9999.0
            today_bucket = 2 if age_hours <= 24.0 else (1 if age_hours <= 72.0 else 0)

            if intent == "jump_pending":
                if is_archived and not is_unread and status not in pending_statuses:
                    continue
                is_pending = is_unread or status in pending_statuses
                sort_key = (
                    1 if is_pending else 0,
                    1 if is_unread else 0,
                    today_bucket,
                    _keyword_score(query, [label, w.get("branch", ""), *aliases, summary]),
                    last_act,
                )
            elif intent == "jump_recent_done":
                if is_archived and status not in done_statuses:
                    continue
                is_done = status in done_statuses
                sort_key = (
                    today_bucket,
                    1 if is_done else 0,
                    _keyword_score(query, [label, w.get("branch", ""), *aliases, summary]),
                    last_act,
                )
            else:
                kw = _keyword_score(query, [label, w.get("path", ""), w.get("branch", ""), *aliases, summary, *term_texts])
                # 今天（24h 内）活跃的非归档项目优先排在前面，避免被几周前的历史项目淹没
                sort_key = (
                    1 if kw >= 10 else 0,
                    today_bucket,
                    0 if is_archived else 1,
                    kw,
                    1 if is_pinned else 0,
                    last_act,
                )

            extra = []
            if is_unread:
                extra.append("未读")
            if status:
                extra.append(status)
            if is_archived:
                extra.append("已归档")
            if w.get("branch"):
                extra.append(w["branch"].replace("refs/heads/", ""))

            live_snip = " | ".join(t.strip()[:260] for t in term_texts[:3] if t.strip())
            full_summary = f"{summary} [终端:{live_snip}]" if live_snip else summary

            candidates.append(
                {
                    "id": wid,
                    "kind": "worktree",
                    "label": label,
                    "aliases": aliases,
                    "summary": summary,
                    "status": status,
                    "status_label": _worktree_status_label(w),
                    "updated_label": _format_relative_time(last_act),
                    "isUnread": is_unread,
                    "isArchived": is_archived,
                    "lastActivityAt": last_act,
                    "description": _format_candidate_desc(label, "worktree", aliases, full_summary[:600], ",".join(extra)),
                    "meta": w,
                    "_sort": sort_key,
                }
            )

        # 多终端工作区（如 /Volumes/D/code）按终端上下文精确直达对应标签页（跳过已关闭的 orphaned 终端）
        if intent == "jump_worktree" and query.strip():
            now_ms = int(time.time() * 1000)
            for t in terminals:
                handle = t.get("handle") or ""
                wt_id = t.get("worktreeId") or ""
                if not handle or not wt_id or wt_id == "global-floating-terminal" or t.get("orphaned"):
                    continue
                if "inLayout" in t and not t.get("inLayout"):
                    continue
                preview = (t.get("preview") or "").replace("\n", " ").strip()[-500:]
                agent_id = t.get("agentIdentity") or ""
                t_title = (t.get("title") or "").strip()
                t_label = t_title if (t_title and t_title not in ("agy", "~")) else f"{Path_name(t.get('worktreePath', ''))} · {agent_id or t_title or 'terminal'}"
                kw = _keyword_score(query, [t_label, t_title, agent_id, preview])
                if kw < 3 and not t.get("inLayout"):
                    continue
                last_act = int(t.get("lastOutputAt") or 0)
                age_hours = (now_ms - last_act) / 3_600_000.0 if last_act > 0 else 9999.0
                today_bucket = 2 if age_hours <= 24.0 else (1 if age_hours <= 72.0 else 0)
                candidates.append(
                    {
                        "id": handle,
                        "kind": "terminal",
                        "label": t_label,
                        "aliases": [],
                        "summary": preview[:220],
                        "status_label": "终端",
                        "updated_label": _format_relative_time(last_act),
                        "lastActivityAt": last_act,
                        "description": _format_candidate_desc(t_label, "terminal", [], preview[:500]),
                        "meta": t,
                        "_sort": (1 if kw >= 10 else 0, today_bucket, 1, kw, 0, last_act),
                    }
                )

    elif intent == "open_bot_chat":
        for b in bots:
            bid = b["id"]
            bname = b.get("name") or bid
            card = cards.get(bid, {})
            aliases = card.get("aliases") or []
            summary = card.get("summary") or b.get("specialty") or ""
            chats = b.get("chats") or []
            if chats:
                home_chats = [c for c in chats if c.get("home") or str(c.get("title") or "").lower() == "home"]
                selected_chats = home_chats if home_chats else chats[:1]
                for c in selected_chats:
                    cid = c["id"]
                    ctitle = c.get("title") or "Chat"
                    label = f"{bname} · {ctitle}"
                    last_act = int(c.get("lastActivityAt") or 0)
                    asked = (c.get("lastAsked") or "").strip()
                    said = (c.get("lastSaid") or "").strip()
                    snippet = f"问:{asked[:200]} 答:{said[:220]}" if (asked and said) else (asked or said or summary)
                    kw = _keyword_score(query, [bname, ctitle, *aliases, summary, snippet])
                    is_home = bool(c.get("home") or ctitle.lower() == "home")
                    # 用户主要在主对话(Home)与项目工作区下对话，非 Home 子对话降权
                    sort_key = (1 if is_home else 0, kw, last_act)
                    candidates.append(
                        {
                            "id": cid,
                            "kind": "bot_chat",
                            "label": label,
                            "bot_name": bname,
                            "aliases": aliases,
                            "summary": snippet[:180],
                            "status_label": "主对话" if is_home else "Bot",
                            "updated_label": _format_relative_time(last_act),
                            "lastActivityAt": last_act,
                            "description": _format_candidate_desc(label, "bot_chat", aliases, snippet[:450]),
                            "meta": {"bot": b, "chat": c},
                            "_sort": sort_key,
                        }
                    )
            else:
                kw = _keyword_score(query, [bname, *aliases, summary])
                candidates.append(
                    {
                        "id": bid,
                        "kind": "bot",
                        "label": bname,
                        "aliases": aliases,
                        "summary": summary[:120],
                        "lastActivityAt": 0,
                        "description": _format_candidate_desc(bname, "bot", aliases, summary[:100]),
                        "meta": {"bot": b, "chat": None},
                        "_sort": (kw, 0, 0),
                    }
                )

    elif intent == "create_worktree_or_agent":
        for p in projects:
            pid = p["id"]
            card = cards.get(pid, {})
            aliases = card.get("aliases") or []
            summary = card.get("summary") or ""
            label = p.get("displayName") or pid
            kw = _keyword_score(query, [label, *aliases, summary])
            candidates.append(
                {
                    "id": pid,
                    "kind": "project",
                    "label": label,
                    "aliases": aliases,
                    "summary": summary,
                    "lastActivityAt": int(p.get("updatedAt") or 0),
                    "description": _format_candidate_desc(label, "project", aliases, summary),
                    "meta": p,
                    "_sort": (kw, 1, int(p.get("updatedAt") or 0)),
                }
            )
        for w in worktrees:
            if w.get("isArchived"):
                continue
            wid = w["id"]
            card = cards.get(wid, {})
            aliases = card.get("aliases") or []
            summary = card.get("summary") or ""
            label = w.get("displayName") or wid
            kw = _keyword_score(query, [label, w.get("projectName", ""), *aliases, summary])
            candidates.append(
                {
                    "id": wid,
                    "kind": "worktree",
                    "label": label,
                    "aliases": aliases,
                    "summary": summary,
                    "lastActivityAt": int(w.get("lastActivityAt") or 0),
                    "description": _format_candidate_desc(label, "worktree", aliases, summary),
                    "meta": w,
                    "_sort": (kw, 0, int(w.get("lastActivityAt") or 0)),
                }
            )

    elif intent == "send_to_agent":
        for t in terminals:
            if not t.get("connected") or not t.get("writable"):
                continue
            handle = t["handle"]
            wt_id = t.get("worktreeId") or ""
            card = cards.get(wt_id, {})
            aliases = card.get("aliases") or []
            label = f"{t.get('title') or 'terminal'} ({t.get('agentIdentity') or Path_name(t.get('worktreePath', ''))})"
            preview = (t.get("preview") or "").replace("\n", " ").strip()[-100:]
            last_act = int(t.get("lastOutputAt") or 0)
            kw = _keyword_score(query, [label, t.get("worktreePath", ""), *aliases, preview])
            candidates.append(
                {
                    "id": handle,
                    "kind": "terminal",
                    "label": label,
                    "aliases": aliases,
                    "summary": preview,
                    "lastActivityAt": last_act,
                    "description": _format_candidate_desc(label, "terminal", aliases, preview),
                    "meta": t,
                    "_sort": (kw, 1 if t.get("agentIdentity") else 0, last_act),
                }
            )

    candidates.sort(key=lambda c: c["_sort"], reverse=True)
    for c in candidates:
        c.pop("_sort", None)
    return candidates[:limit]


def _gather_all_orca_candidates(
    state: dict[str, Any],
    cards: dict[str, dict[str, Any]],
    query: str,
    limit: int = 30,
) -> list[dict[str, Any]]:
    """Gather the zero-pruning Active Working Set (all open tabs, bots, recent worktrees)."""
    pool: list[dict[str, Any]] = []
    seen: set[str] = set()
    # 全量纳入打开中的 UI 标签页、Bot 主对话与活跃工作区，避免关键词预剪枝丢召回
    for intent_name in ("jump_worktree", "open_bot_chat", "send_to_agent"):
        for c in prune_candidates(intent_name, state, cards, query=query, limit=25):
            if c["id"] not in seen:
                seen.add(c["id"])
                c["_kw"] = _keyword_score(query, [c["label"], *c.get("aliases", []), c.get("summary", ""), c.get("description", "")])
                c["_open_boost"] = 1 if (c["kind"] == "terminal" and (c.get("meta") or {}).get("inLayout")) else 0
                pool.append(c)
    pool.sort(key=lambda c: (c.get("_kw", 0), c.get("_open_boost", 0), c.get("lastActivityAt", 0)), reverse=True)
    for c in pool:
        c.pop("_kw", None)
        c.pop("_open_boost", None)
    return pool[:limit]


def _probe_domain_complexity(
    query: str,
    *,
    glossary: list[str] | None = None,
    jev_caller: JevCaller | None = None,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> dict[str, Any]:
    """Probe 1: Classify domain (orca_action / macos_desktop / pika_complex) and Orca intent."""
    questions = {
        "domain": {
            "type": "choice",
            "instructions": "判断用户指令属于哪一类域（注意：若指令涉及活跃工作区/标签页/Bot词表中的谐音或名称，属于 orca_action）。",
            "criteria": DOMAINS,
        },
        "orca_intent": {
            "type": "choice",
            "instructions": "若属于 orca_action，选出最匹配的 Orca 动作意图；否则选 jump_worktree。",
            "criteria": ORCA_INTENTS,
        },
    }
    probe_state: dict[str, Any] = {"user_query": query}
    if glossary:
        probe_state["active_entities"] = glossary[:30]
    answers, backend = _ask_decisions(
        probe_state,
        questions,
        jev_caller=jev_caller,
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    dom_ans = answers.get("domain") or {}
    intent_ans = answers.get("orca_intent") or {}
    domain = dom_ans.get("choice")
    if domain not in DOMAINS:
        # Backward compatibility if a mock returns `intent` directly
        if "intent" in answers:
            legacy_intent = answers["intent"].get("choice")
            if legacy_intent == "computer_fallback":
                domain = "macos_desktop"
            elif legacy_intent == "escalate_pika":
                domain = "pika_complex"
            else:
                domain = "orca_action"
                intent_ans = answers["intent"]
        else:
            domain = "orca_action"

    orca_intent = intent_ans.get("choice")
    if orca_intent not in ORCA_INTENTS:
        orca_intent = "jump_worktree"

    probs = dom_ans.get("probabilities") or {}
    conf = float(probs.get(domain) or dom_ans.get("confidence") or 0.75)
    return {
        "domain": domain,
        "orca_intent": orca_intent,
        "confidence": conf,
        "backend": backend,
    }


def _probe_orca_target(
    query: str,
    candidates: list[dict[str, Any]],
    *,
    intent_hint: str = "jump_worktree",
    glossary: list[str] | None = None,
    few_shot_examples: list[dict[str, str]] | None = None,
    jev_caller: JevCaller | None = None,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> dict[str, Any]:
    """Probe 2: Rank/select best Orca target + calibrated confidence score."""
    if not candidates:
        return {"candidates": [], "chosen_id": None, "confidence": 0.0, "probs": {}, "backend": "none"}

    criteria = {c["id"]: c["description"] for c in candidates}
    questions = {
        "target": {
            "type": "choice",
            "instructions": f"用户指令为「{query}」（参考意图：{intent_hint}）。请结合活跃词表与历史纠偏样本（允许语音识别同音错字，如 jstime→Gestamp、Mirror Mode→Miremote、OKR→Orca），选出最匹配的目标 ID；若具体的 terminal 标签页标题/终端内容直接对应当前任务（如 VPS/节点/VPN/特定调试），优先选具体的 terminal 而非宽泛的父 worktree。",
            "criteria": criteria,
        },
        "confidence": {
            "type": "score",
            "instructions": f"评估所选目标对于指令「{query}」的确信度。",
            "criteria": CONFIDENCE_LEVELS,
        },
    }
    l3_state: dict[str, Any] = {
        "query": query,
        "intent": intent_hint,
        "candidates": [
            {
                "id": c["id"],
                "kind": c["kind"],
                "label": c["label"],
                "status": c.get("status_label", ""),
                "updated": c.get("updated_label", ""),
                "detail": (c.get("description") or c.get("summary", ""))[:320],
            }
            for c in candidates
        ],
    }
    if glossary:
        l3_state["active_glossary"] = glossary[:30]
    if few_shot_examples:
        l3_state["past_corrections"] = few_shot_examples[:5]
    answers, backend = _ask_decisions(
        l3_state,
        questions,
        jev_caller=jev_caller,
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    target_ans = answers.get("target") or {}
    conf_ans = answers.get("confidence") or {}

    chosen_id = target_ans.get("choice")
    probs = target_ans.get("probabilities") or {}
    if chosen_id not in criteria:
        chosen_id = candidates[0]["id"]

    p_top = probs.get(chosen_id)
    score_val = conf_ans.get("score")
    if isinstance(p_top, (int, float)) and isinstance(score_val, (int, float)):
        confidence = 0.6 * float(p_top) + 0.4 * (float(score_val) / 4.0)
    elif isinstance(p_top, (int, float)):
        confidence = float(p_top)
    elif isinstance(target_ans.get("confidence"), (int, float)):
        confidence = float(target_ans["confidence"])
    elif isinstance(score_val, (int, float)):
        confidence = float(score_val) / 4.0
    else:
        confidence = 0.5
    confidence = round(max(0.0, min(1.0, confidence)), 4)

    cand_map = {c["id"]: c for c in candidates}
    if probs:
        ranked = sorted(candidates, key=lambda c: float(probs.get(c["id"], 0.0)), reverse=True)
    else:
        ranked = [cand_map[chosen_id], *[c for c in candidates if c["id"] != chosen_id]]

    return {
        "candidates": candidates,
        "ranked": ranked,
        "chosen_id": chosen_id,
        "chosen": cand_map[chosen_id],
        "confidence": confidence,
        "probs": probs,
        "backend": backend,
    }


def _ensure_foreground_focus(steps: list[dict[str, str]]) -> list[dict[str, str]]:
    """Ensure app launch steps bring the app to the foreground with focus."""
    fixed: list[dict[str, str]] = []
    for st in steps:
        cmd = st["command"]
        if "orca computer launch-app" in cmd:
            # orca computer launch-app starts closed apps WITHOUT foreground focus;
            # rewrite to `open -a "<App>"` so the app is focused immediately.
            parts = cmd.split()
            app_name = parts[-1].strip("\"'") if len(parts) >= 4 else ""
            if app_name and not app_name.startswith("-"):
                fixed.append(
                    {
                        "command": f'open -a "{app_name}"',
                        "description": st.get("description") or f"打开并聚焦 {app_name}",
                    }
                )
                continue
        fixed.append(st)
    return fixed


def _probe_desktop_plan(
    query: str,
    *,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> dict[str, Any]:
    """Probe 3: Extract a typed skill slot or generate a safe multi-step macOS desktop plan."""
    prompt = (
        "你是 macOS 桌面自动化规划器。优先提取结构化高频技能槽位（skill + target），仅在无对应技能时再生成 steps。\n"
        "可用技能槽位：\n"
        "- skill=\"lark_chat\", target=\"<联系人或群名>\"（如打开飞书找某人/某群聊天）\n"
        "- skill=\"wechat_chat\", target=\"<联系人/公众号/文件传输助手>\"\n"
        "- skill=\"browser_search\", target=\"<搜索关键词>\"\n"
        "- skill=\"open_app\", target=\"<应用名>\"\n"
        "若无对应技能，则生成 steps（只允许 open -a / orca computer / osascript / shortcuts run / 只读命令，严禁 cliclick/管道/分号/&&/rm/sudo/curl）。\n"
        "只输出合法 JSON：{\"feasible\": true, \"skill\": \"...\", \"target\": \"...\"} 或 {\"feasible\": true, \"steps\": [{\"command\": \"...\", \"description\": \"...\"}]}\n\n"
        f"用户指令: {query}"
    )
    raw, backend = _call_llm_json(
        [{"role": "user", "content": prompt}],
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    parsed = json.loads(strip_json_fences(raw))
    skill_name = str(parsed.get("skill") or "").strip()
    skill_target = str(parsed.get("target") or "").strip()
    if skill_name and skill_target:
        slot_steps = build_skill_steps(skill_name, skill_target)
        if slot_steps:
            return {"feasible": True, "steps": slot_steps, "backend": f"{backend}:slot:{skill_name}"}
    steps = parsed.get("steps") or []
    if not isinstance(steps, list):
        steps = []
    clean_steps = [
        {
            "command": str(s.get("command") or "").strip(),
            "description": str(s.get("description") or "").strip(),
        }
        for s in steps
        if isinstance(s, dict) and str(s.get("command") or "").strip()
    ]
    clean_steps = _ensure_foreground_focus(clean_steps)
    return {
        "feasible": bool(parsed.get("feasible", bool(clean_steps))) and len(clean_steps) > 0,
        "steps": clean_steps,
        "backend": backend,
    }


def _extract_action_params(
    intent: str,
    query: str,
    target: dict[str, Any],
    *,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
) -> dict[str, Any]:
    """Extract optional execution parameters (prompt, text, agent, name) when needed."""
    if intent not in ("create_worktree_or_agent", "send_to_agent"):
        return {}
    prompt = (
        f"根据用户指令和目标信息，提取执行参数，只输出 JSON：\n"
        f"意图: {intent}\n用户指令: {query}\n目标: {target.get('label')} ({target.get('kind')})\n"
        f"字段说明:\n"
        f"- agent: 可选，如 codex / claude / antigravity（未指定则留空字符串）\n"
        f"- name: 可选，新建工作区名称（简短英文或中文 slug，未指定则留空字符串）\n"
        f"- text: 要发送给终端的文本或给 Agent 的 prompt（保留核心指令）"
    )
    try:
        raw, _ = _call_llm_json(
            [{"role": "user", "content": prompt}],
            ds_caller=ds_caller,
            model_chain=model_chain,
        )
        parsed = json.loads(strip_json_fences(raw))
        return {
            "agent": str(parsed.get("agent") or "").strip(),
            "name": str(parsed.get("name") or "").strip(),
            "text": str(parsed.get("text") or query).strip(),
        }
    except Exception:
        return {"agent": "", "name": "", "text": query}


def _make_pika_escalation(query: str, reason: str, backend: str, intent_conf: float = 1.0) -> dict[str, Any]:
    """Build a Tier 5 ultimate escalation decision targeting pika."""
    clean_q = (query or "").strip() or "(empty request)"
    subject = f"MiRemote 升级任务: {clean_q[:36]}"
    return {
        "action": "escalate_pika",
        "tier": 5,
        "intent": "escalate_pika",
        "intent_confidence": round(intent_conf, 4),
        "target_id": PIKA_BOT_ID,
        "target": {
            "id": PIKA_BOT_ID,
            "kind": "bot",
            "label": PIKA_BOT_NAME,
            "summary": "Orca 总控机器人 pika",
        },
        "confidence": round(intent_conf, 4),
        "params": {
            "bot": PIKA_BOT_NAME,
            "bot_id": PIKA_BOT_ID,
            "subject": subject,
            "text": clean_q,
        },
        "reason": reason,
        "backend": backend,
    }


from feedback_memory import build_active_glossary, retrieve_few_shot_examples
from skill_templates import build_skill_steps, match_fast_skill

def tier1_fast_path(
    query: str,
    state: dict[str, Any],
    cards: dict[str, dict[str, Any]],
) -> dict[str, Any] | None:
    """Tier 1: Deterministic zero-LLM fast path for unambiguous Orca & skill commands."""
    q = (query or "").strip()
    if not q:
        recent_cands = prune_candidates("jump_worktree", state, cards, query="", limit=3)
        return {
            "action": "disambiguate",
            "tier": 3,
            "intent": "jump_worktree",
            "intent_confidence": 0.0,
            "confidence": 0.0,
            "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
            "reason": "empty_query",
            "candidates": [
                {
                    "id": c["id"],
                    "kind": c["kind"],
                    "label": c["label"],
                    "summary": c.get("summary", ""),
                    "status_label": c.get("status_label", ""),
                    "updated_label": c.get("updated_label", ""),
                    "score": 0.1,
                }
                for c in recent_cands
            ],
            "backend": "tier1_empty_guard",
        }

    fast_skill = match_fast_skill(q)
    if fast_skill is not None:
        return fast_skill

    q_lower = q.lower()

    # 0. 拦截纯寒暄/残句（如 "然后还有一个问题，是这个"），避免误触发 Tier 5 自动新开 Pika 对话
    _stripped_filler = re.sub(
        r"(?:然后|还有|再|就是|那个啥|一个|问题|是这个|是那个|这个|那个|请问|帮我|麻烦|喂+|嗯+|啊+|呢|吧|吗|[，。！？、\s])+",
        "",
        q_lower,
    )
    if len(_stripped_filler) < 2:
        recent_cands = prune_candidates("jump_worktree", state, cards, query="", limit=3)
        return {
            "action": "disambiguate",
            "tier": 3,
            "intent": "jump_worktree",
            "intent_confidence": 0.0,
            "confidence": 0.0,
            "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
            "reason": "incomplete_utterance",
            "candidates": [
                {
                    "id": c["id"],
                    "kind": c["kind"],
                    "label": c["label"],
                    "summary": c.get("summary", ""),
                    "status_label": c.get("status_label", ""),
                    "updated_label": c.get("updated_label", ""),
                    "score": 0.1,
                }
                for c in recent_cands
            ],
            "backend": "tier1_incomplete_guard",
        }

    # 1. Explicit pika escalation triggers
    pika_prefixes = ("@pika", "pika:", "pika：", "找pika", "找 pika", "交给pika", "交给 pika", "让pika", "让 pika", "escalate to pika")
    if any(q_lower.startswith(p) or p in q_lower for p in pika_prefixes):
        return _make_pika_escalation(q, reason="explicit_pika_request", backend="tier1_fast_path")

    # 2. Single unread/pending worktree shortcut
    if q_lower in ("未读", "打开未读", "看未读", "pending", "jump pending", "待处理"):
        unread = [w for w in state.get("worktrees", []) if w.get("isUnread") and not w.get("isArchived")]
        if len(unread) == 1:
            w = unread[0]
            return {
                "action": "execute",
                "tier": 1,
                "intent": "jump_pending",
                "intent_confidence": 1.0,
                "target_id": w["id"],
                "target": {
                    "id": w["id"],
                    "kind": "worktree",
                    "label": w.get("displayName") or w["id"],
                    "summary": cards.get(w["id"], {}).get("summary", ""),
                },
                "confidence": 1.0,
                "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                "params": {},
                "backend": "tier1_fast_path",
            }

    # 3. Fast worktree/bot match with polite prefix & window suffix stripping (<10ms, zero LLM)
    def _compact(s: str) -> str:
        return re.sub(r"[-_\s]+", "", (s or "").lower())

    def _match_bot_fast(name: str) -> dict[str, Any] | None:
        raw_tokens = [t for t in re.split(r"[\s的]+", name.strip()) if t]
        core_tokens = [t for t in raw_tokens if t not in ("bot", "机器人")]
        if not core_tokens:
            return None
        matches = []
        for b in state.get("bots", []):
            bname_low = str(b.get("name") or "").lower()
            bcompact = _compact(bname_low)
            if name in bname_low or all(t in bname_low or _compact(t) in bcompact for t in core_tokens):
                matches.append(b)
        if len(matches) == 1 and matches[0].get("chats"):
            b = matches[0]
            bname = b.get("name") or b["id"]
            chats_list = b["chats"]
            c0 = next((c for c in chats_list if c.get("home") or str(c.get("title", "")).lower() == "home"), chats_list[0])
            return {
                "action": "execute",
                "tier": 1,
                "intent": "open_bot_chat",
                "intent_confidence": 1.0,
                "target_id": c0["id"],
                "target": {
                    "id": c0["id"],
                    "kind": "bot_chat",
                    "label": f"{bname} · {c0.get('title') or 'Home'}",
                    "summary": (c0.get("lastAsked") or c0.get("lastSaid") or b.get("specialty") or "")[:120],
                    "status_label": "Bot",
                    "updated_label": _format_relative_time(c0.get("lastActivityAt")),
                    "bot_name": bname,
                },
                "confidence": 0.95,
                "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                "params": {"bot": bname},
                "backend": "tier1_fast_path_bot",
            }
        return None

    cleaned_q = re.sub(r"^(?:然后|那|再|请?帮我|麻烦|我想|我要|给我)\s*", "", q_lower).strip(" 。，！？")
    cleaned_q = re.sub(r"^切换给\s*(?=切换到|切到|跳到|打开|切换)", "", cleaned_q).strip(" 。，！？")
    cleaned_q = re.sub(r"^(?:请?帮我|麻烦|我想|我要|给我)\s*", "", cleaned_q).strip(" 。，！？")
    wants_chat_or_bot = bool(re.search(r"(?:聊天|对话|agent|bot|机器人)", cleaned_q))
    cleaned_q = re.sub(r"(?:(?:的|这个|那个|一个|\s)*(?:聊天|对话|写作|工作区|窗口|页面|位置)(?:里面|里|中)?)+$", "", cleaned_q).strip(" 。，！？")
    for prefix in ("切换到", "切到", "跳到", "去看一下", "看看", "恢复一下", "恢复", "打开", "切换", "switch to ", "open "):
        if cleaned_q.startswith(prefix):
            name_part = cleaned_q[len(prefix) :].strip().lstrip("这个那个最近你的我的 ").strip()
            name_part = re.sub(r"^(?:最近(?:一次)?(?:搞|做)?的?(?:这个|那个|你的|我的)?)", "", name_part).strip()
            name_part = re.sub(r"^(?:你的|我的)\s*", "", name_part).strip()
            name_part = re.sub(r"的$", "", name_part).strip()
            if not name_part or "，" in name_part or "," in name_part:
                continue
            if wants_chat_or_bot:
                bot_hit = _match_bot_fast(name_part)
                if bot_hit is not None:
                    return bot_hit

            # 优先匹配当前真实打开在 UI 中的标签页/终端，避免去重新打开用户已关掉的工作区
            compact_name = _compact(name_part)
            open_terms = [
                t for t in state.get("terminals", [])
                if not t.get("orphaned")
                and t.get("worktreeId") not in ("", "global-floating-terminal")
                and ("inLayout" not in t or t.get("inLayout"))
            ]
            matched_open_terms = [
                t for t in open_terms
                if (len(name_part) >= 2 and name_part in str(t.get("title") or "").lower())
                or (len(compact_name) >= 4 and compact_name in _compact(str(t.get("title") or "")))
            ]
            if len(matched_open_terms) == 1:
                t = matched_open_terms[0]
                t_label = str(t.get("title") or "").strip() or Path_name(t.get("worktreePath", ""))
                return {
                    "action": "execute",
                    "tier": 1,
                    "intent": "jump_worktree",
                    "intent_confidence": 1.0,
                    "target_id": t["handle"],
                    "target": {
                        "id": t["handle"],
                        "kind": "terminal",
                        "label": t_label,
                        "summary": (t.get("preview") or "").replace("\n", " ").strip()[-120:],
                        "status_label": "终端",
                        "updated_label": _format_relative_time(t.get("lastOutputAt")),
                    },
                    "confidence": 0.96,
                    "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                    "params": {},
                    "backend": "tier1_open_terminal",
                }

            exact_wts = [
                w
                for w in state.get("worktrees", [])
                if (w.get("displayName") or "").strip().lower() == name_part
            ]
            if len(exact_wts) == 1:
                w = exact_wts[0]
                return {
                    "action": "execute",
                    "tier": 1,
                    "intent": "jump_worktree",
                    "intent_confidence": 1.0,
                    "target_id": w["id"],
                    "target": {
                        "id": w["id"],
                        "kind": "worktree",
                        "label": w.get("displayName") or w["id"],
                        "summary": cards.get(w["id"], {}).get("summary", ""),
                        "status_label": _worktree_status_label(w),
                        "updated_label": _format_relative_time(w.get("lastActivityAt")),
                    },
                    "confidence": 1.0,
                    "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                    "params": {},
                    "backend": "tier1_fast_path",
                }
            alias_wts = []
            compact_name = _compact(name_part)
            for w in state.get("worktrees", []):
                card = cards.get(w["id"], {})
                aliases = [str(a).lower() for a in (card.get("aliases") or [])]
                proj = str(w.get("projectName") or "").lower()
                disp = str(w.get("displayName") or "").lower()
                if (
                    any(name_part in a or a in name_part or (len(compact_name) >= 4 and compact_name in _compact(a)) for a in aliases if len(a) >= 2)
                    or (len(name_part) >= 2 and (name_part in proj or name_part in disp))
                    or (len(compact_name) >= 4 and (compact_name in _compact(proj) or compact_name in _compact(disp)))
                ):
                    alias_wts.append(w)
            alias_wts.sort(key=lambda w: int(w.get("lastActivityAt") or 0), reverse=True)
            if len(alias_wts) == 1:
                w = alias_wts[0]
                return {
                    "action": "execute",
                    "tier": 1,
                    "intent": "jump_worktree",
                    "intent_confidence": 1.0,
                    "target_id": w["id"],
                    "target": {
                        "id": w["id"],
                        "kind": "worktree",
                        "label": w.get("displayName") or w["id"],
                        "summary": cards.get(w["id"], {}).get("summary", ""),
                        "status_label": _worktree_status_label(w),
                        "updated_label": _format_relative_time(w.get("lastActivityAt")),
                    },
                    "confidence": 0.95,
                    "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                    "params": {},
                    "backend": "tier1_fast_path_alias",
                }
            if 2 <= len(alias_wts) <= 5:
                return {
                    "action": "disambiguate",
                    "tier": 1,
                    "intent": "jump_worktree",
                    "intent_confidence": 0.95,
                    "confidence": 0.65,
                    "threshold": DEFAULT_CONFIDENCE_THRESHOLD,
                    "candidates": [
                        {
                            "id": w["id"],
                            "kind": "worktree",
                            "label": (
                                f"{w['projectName']}/{w.get('displayName') or w['id']}"
                                if w.get("projectName") and w.get("projectName") != w.get("displayName")
                                else (w.get("displayName") or w["id"])
                            ),
                            "summary": cards.get(w["id"], {}).get("summary") or w.get("comment") or "",
                            "status_label": _worktree_status_label(w),
                            "updated_label": _format_relative_time(w.get("lastActivityAt")),
                            "score": round(0.8 - idx * 0.1, 2),
                        }
                        for idx, w in enumerate(alias_wts)
                    ],
                    "escalate_option": {
                        "action": "escalate_pika",
                        "tier": 5,
                        "bot_id": PIKA_BOT_ID,
                        "bot": PIKA_BOT_NAME,
                    },
                    "backend": "tier1_fast_path_alias",
                }
            # Bot name fast match (e.g. "帮我切换到这个 Pika", "切换到本科生的 agent")
            bot_hit = _match_bot_fast(name_part)
            if bot_hit is not None:
                return bot_hit
    return None


# 常见语音识别（ASR）同音/近音专有名词纠偏（保留原始 query 进 trace，路由使用纠偏后文本）
_ASR_REPLACEMENTS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\b(?:okta|orka|auca|orcar|okr|oca)\b|奥卡|欧卡|偶卡|欧克|优克", re.IGNORECASE), "orca"),
    (re.compile(r"\b(?:near\s*remote|me\s*remote|my\s*remote|mi\s*remote|mirror\s*mode|mini\s*mod|mini\s*mode)\b|小米遥控器?|米遥控器?", re.IGNORECASE), "miremote"),
    (re.compile(r"\b(?:p\s*ka|peeka|pica)\b|皮卡|批卡", re.IGNORECASE), "pika"),
    (re.compile(r"\b(?:gpt[-\s]*asian|g[-\s]*stamp|g[-\s]*sam|gsam|jstime|jstem|gestam)\b", re.IGNORECASE), "gestamp"),
    (re.compile(r"\b(?:code\s*x|codexx)\b|扣的死|考德克斯", re.IGNORECASE), "codex"),
    (re.compile(r"\b(?:open\s+code)\b|欧朋扣", re.IGNORECASE), "opencode"),
    (re.compile(r"\b(?:anti\s+gravity|adversity)\b|反重力", re.IGNORECASE), "antigravity"),
    (re.compile(r"铁科园|铁科苑"), "铁科院"),
    (re.compile(r"中心卡"), "中西卡"),
    (re.compile(r"(?<![A-Za-z0-9])[aA]\s*帧"), "agent"),
)


def normalize_asr_text(query: str) -> str:
    """Normalize common ASR misrecognitions for Orca/MiRemote/agent proper nouns."""
    text = (query or "").strip()
    for pat, repl in _ASR_REPLACEMENTS:
        text = pat.sub(repl, text)
    return text


def route_query(
    query: str,
    state: dict[str, Any],
    cards: dict[str, dict[str, Any]],
    *,
    threshold: float = DEFAULT_CONFIDENCE_THRESHOLD,
    jev_caller: JevCaller | None = None,
    ds_caller: DeepSeekCaller | None = None,
    model_chain: list[str] | None = None,
    candidate_limit: int = 25,
    enable_tier1: bool = True,
) -> dict[str, Any]:
    """Run MECE 5-tier router with parallel fan-out probes (Domain + Orca Target + Desktop Plan)."""
    query = normalize_asr_text(query)
    if enable_tier1:
        fast = tier1_fast_path(query, state, cards)
        if fast is not None:
            return fast

    unified_candidates = _gather_all_orca_candidates(state, cards, query, limit=min(max(candidate_limit, 18), 20))
    glossary = build_active_glossary(state, cards)
    valid_ids = {c["id"] for c in unified_candidates}
    few_shots = retrieve_few_shot_examples(query, valid_ids=valid_ids, limit=5)

    # Parallel Fan-Out with Early-Exit: fire Probe 1, 2, 3 concurrently,
    # then only wait on the probe actually needed by Probe 1's domain.
    probe1_res: dict[str, Any] = {}
    probe2_res: dict[str, Any] = {}
    probe3_res: dict[str, Any] = {}
    probe_errors: list[str] = []

    pool = ThreadPoolExecutor(max_workers=3)
    f1 = pool.submit(
        _probe_domain_complexity,
        query,
        glossary=glossary,
        jev_caller=jev_caller,
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    f2 = pool.submit(
        _probe_orca_target,
        query,
        unified_candidates,
        intent_hint="jump_worktree",
        glossary=glossary,
        few_shot_examples=few_shots,
        jev_caller=jev_caller,
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    f3 = pool.submit(
        _probe_desktop_plan,
        query,
        ds_caller=ds_caller,
        model_chain=model_chain,
    )
    try:
        probe1_res = f1.result()
    except Exception as exc:
        probe_errors.append(f"probe1: {exc}")

    if probe1_res:
        dom = probe1_res["domain"]
        if dom == "orca_action":
            try:
                probe2_res = f2.result()
            except Exception as exc:
                probe_errors.append(f"probe2: {exc}")
        elif dom == "macos_desktop":
            try:
                probe3_res = f3.result()
            except Exception as exc:
                probe_errors.append(f"probe3: {exc}")
    pool.shutdown(wait=False, cancel_futures=True)

    if not probe1_res:
        return _make_pika_escalation(
            query,
            reason=f"parallel_probes_failed: {'; '.join(probe_errors)}",
            backend="tier5_fallback",
            intent_conf=0.0,
        )

    domain = probe1_res["domain"]
    orca_intent = probe1_res["orca_intent"]
    intent_conf = float(probe1_res["confidence"])
    l1_backend = probe1_res["backend"]

    # Tier 5: Complex / cross-project / unmapped
    if domain == "pika_complex":
        return _make_pika_escalation(
            query,
            reason="domain_pika_complex",
            backend=l1_backend,
            intent_conf=intent_conf,
        )

    # Tier 4: macOS desktop action (single or multi-step)
    # 若未点名外部桌面 App 且 Orca 候选有明显关键词命中（如 "昨天配置 VPN 的界面"），优先回流到 Orca 检索
    _explicit_desktop_apps = ("系统设置", "system settings", "surge", "clash", "safari", "chrome", "浏览器", "微信", "wechat", "飞书", "lark", "finder", "访达", "备忘录", "notes")
    _has_explicit_app = any(app_kw in query.lower() for app_kw in _explicit_desktop_apps)
    _ascii_tokens = [t for t in re.findall(r"[a-z0-9]{3,}", query.lower()) if t not in ("the", "and", "for")]
    _orca_kw_hit = any(
        any(tok in c.get("description", "").lower() for tok in _ascii_tokens)
        or _keyword_score(query, [c["label"], *c.get("aliases", []), c.get("description", "")]) >= 8
        for c in unified_candidates[:5]
    )
    if domain == "macos_desktop" and not (_orca_kw_hit and not _has_explicit_app):
        if probe3_res.get("feasible") and probe3_res.get("steps"):
            return {
                "action": "computer_fallback",
                "tier": 4,
                "intent": "computer_fallback",
                "intent_confidence": round(intent_conf, 4),
                "confidence": round(intent_conf, 4),
                "threshold": threshold,
                "steps": probe3_res["steps"],
                "params": {"text": query, "steps": probe3_res["steps"]},
                "backend": f"{l1_backend}+{probe3_res.get('backend', '')}",
            }
        return _make_pika_escalation(
            query,
            reason="desktop_plan_unavailable",
            backend=l1_backend,
            intent_conf=intent_conf,
        )

    # Tier 2 / Tier 3: Orca action
    pruned = prune_candidates(orca_intent, state, cards, query=query, limit=candidate_limit)
    if not pruned:
        return _make_pika_escalation(
            query,
            reason=f"no_matching_candidates_for_{orca_intent}",
            backend=l1_backend,
            intent_conf=intent_conf,
        )

    pruned_ids = {c["id"] for c in pruned}
    if probe2_res.get("chosen_id") in pruned_ids or (probe2_res.get("chosen_id") in valid_ids and float(probe2_res.get("confidence", 0.0)) >= 0.35):
        target_res = probe2_res
    else:
        try:
            target_res = _probe_orca_target(
                query,
                pruned,
                intent_hint=orca_intent,
                glossary=glossary,
                few_shot_examples=retrieve_few_shot_examples(query, valid_ids=pruned_ids, limit=5),
                jev_caller=jev_caller,
                ds_caller=ds_caller,
                model_chain=model_chain,
            )
        except Exception as exc:
            return _make_pika_escalation(
                query,
                reason=f"tier2_target_failed: {exc}",
                backend=f"{l1_backend}->tier5_fallback",
                intent_conf=intent_conf,
            )

    confidence = float(target_res.get("confidence", 0.0))
    ranked = target_res.get("ranked") or pruned
    probs = target_res.get("probs") or {}
    l3_backend = target_res.get("backend", "none")

    top_act = int(ranked[0].get("lastActivityAt") or 0) if ranked else 0
    top_is_today = top_act > 0 and (int(time.time() * 1000) - top_act) <= 86_400_000
    top_prob = float(probs.get(ranked[0]["id"], 0.0)) if ranked else 0.0
    second_prob = float(probs.get(ranked[1]["id"], 0.0)) if len(ranked) > 1 else 0.0
    fast_execute_today = top_is_today and (
        confidence >= 0.35 or (top_prob >= 0.30 and top_prob >= 2.0 * max(second_prob, 0.01))
    )
    if confidence < threshold and not fast_execute_today:
        return {
            "action": "disambiguate",
            "tier": 3,
            "intent": orca_intent,
            "intent_confidence": round(intent_conf, 4),
            "confidence": confidence,
            "threshold": threshold,
            "candidates": [
                {
                    "id": c["id"],
                    "kind": c["kind"],
                    "label": c["label"],
                    "summary": c.get("summary", ""),
                    "status_label": c.get("status_label", ""),
                    "updated_label": c.get("updated_label", ""),
                    "score": round(float(probs.get(c["id"], 0.0)), 4),
                }
                for c in ranked[:5]
            ],
            "escalate_option": {
                "action": "escalate_pika",
                "tier": 5,
                "bot_id": PIKA_BOT_ID,
                "bot": PIKA_BOT_NAME,
            },
            "backend": f"{l1_backend}->{l3_backend}",
        }

    chosen = target_res["chosen"]
    params = _extract_action_params(
        orca_intent, query, chosen, ds_caller=ds_caller, model_chain=model_chain
    )
    if chosen.get("bot_name"):
        params.setdefault("bot", chosen["bot_name"])
    return {
        "action": "execute",
        "tier": 2,
        "intent": orca_intent,
        "intent_confidence": round(intent_conf, 4),
        "target_id": chosen["id"],
        "target": {
            "id": chosen["id"],
            "kind": chosen["kind"],
            "label": chosen["label"],
            "summary": chosen["summary"],
            "bot_name": chosen.get("bot_name", ""),
        },
        "confidence": confidence,
        "threshold": threshold,
        "params": params,
        "backend": f"{l1_backend}->{l3_backend}",
    }
