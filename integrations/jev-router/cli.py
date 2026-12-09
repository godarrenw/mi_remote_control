"""Fast CLI entrypoint for jev-router."""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

# Ensure local directory is importable regardless of cwd
sys.path.insert(0, str(Path(__file__).resolve().parent))

from card_indexer import index_state, load_cards_cache
from config import CARDS_CACHE_PATH, DEFAULT_CONFIDENCE_THRESHOLD
from decision_tree import prune_candidates, route_query
from executor import execute_decision
from state_collector import collect_state
from trace_logger import TRACES_PATH, append_trace, read_traces


def cmd_route(args: argparse.Namespace) -> int:
    t0 = time.perf_counter()
    state = collect_state()
    if args.refresh_index or not CARDS_CACHE_PATH.exists():
        cards, _ = index_state(state)
    else:
        cards = load_cards_cache()

    decision = route_query(
        args.text,
        state,
        cards,
        threshold=args.threshold,
    )
    output: dict = {"decision": decision}
    if args.execute or args.dry_run:
        exec_res = execute_decision(
            decision,
            confirm=args.confirm,
            dry_run=args.dry_run,
        )
        output["execution"] = exec_res
    append_trace(
        query=args.text,
        decision=decision,
        execution=output.get("execution"),
        state=state,
        audio_path=args.audio_path or "",
        duration_ms=(time.perf_counter() - t0) * 1000.0,
    )

    if args.json:
        print(json.dumps(output, ensure_ascii=False, indent=2))
    else:
        print(f"Tier {decision.get('tier', '?')} | action={decision.get('action')} | intent={decision.get('intent')} | conf={decision.get('confidence')}")
        if decision.get("target"):
            print(f"Target: {decision['target'].get('label')} ({decision['target'].get('id')})")
        if "execution" in output:
            print(f"Execution: {json.dumps(output['execution'], ensure_ascii=False)}")
    return 0


def cmd_index(args: argparse.Namespace) -> int:
    state = collect_state()
    cards, stats = index_state(state, force=args.force)
    payload = {
        "ok": True,
        "cache_path": str(CARDS_CACHE_PATH),
        "stats": stats,
        "card_count": len(cards),
    }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        print(f"Indexed {stats['total']} items (cached={stats['cached']}, updated={stats['updated']}, fallback={stats['fallback']}) -> {CARDS_CACHE_PATH}")
    return 0


def cmd_list_candidates(args: argparse.Namespace) -> int:
    state = collect_state()
    cards = load_cards_cache()
    if args.intent:
        cands = prune_candidates(args.intent, state, cards, query=args.query or "", limit=args.limit)
        payload = {"intent": args.intent, "count": len(cands), "candidates": cands}
    else:
        payload = {
            "worktrees": len(state.get("worktrees", [])),
            "projects": len(state.get("projects", [])),
            "bots": len(state.get("bots", [])),
            "terminals": len(state.get("terminals", [])),
            "cached_cards": len(cards),
            "state": state,
        }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        if args.intent:
            for c in payload["candidates"]:
                print(f"- [{c['kind']}] {c['label']} ({c['id']}) | {c['summary']}")
        else:
            print(f"worktrees={payload['worktrees']} projects={payload['projects']} bots={payload['bots']} terminals={payload['terminals']} cached_cards={payload['cached_cards']}")
    return 0


def cmd_traces(args: argparse.Namespace) -> int:
    traces = read_traces(limit=args.limit)
    if args.json:
        print(json.dumps({"trace_path": str(TRACES_PATH), "count": len(traces), "traces": traces}, ensure_ascii=False, indent=2))
    else:
        print(f"Traces ({len(traces)} from {TRACES_PATH}):")
        for t in traces:
            d = t.get("decision") or {}
            print(f"- [{t.get('iso_time')}] app={t.get('frontmost_app')} q={t.get('query')!r} -> T{d.get('tier')} {d.get('action')} ({d.get('backend')})")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="jev-router", description="JEV + DeepSeek hybrid Orca router")
    sub = parser.add_subparsers(dest="command", required=True)

    p_route = sub.add_parser("route", help="Route a user utterance through the 5-tier decision tree")
    p_route.add_argument("text", help="User utterance or command")
    p_route.add_argument("--execute", action="store_true", help="Execute the routed action")
    p_route.add_argument("--confirm", action="store_true", help="Confirm risky computer-use or Tier 5 pika escalation")
    p_route.add_argument("--dry-run", action="store_true", help="Preview command without executing")
    p_route.add_argument("--threshold", type=float, default=DEFAULT_CONFIDENCE_THRESHOLD, help="Disambiguation confidence threshold")
    p_route.add_argument("--refresh-index", action="store_true", help="Refresh DeepSeek card cache before routing")
    p_route.add_argument("--audio-path", default="", help="Optional WAV recording path for audit trace")
    p_route.add_argument("--json", action="store_true", help="Emit JSON output")
    p_route.set_defaults(func=cmd_route)

    p_traces = sub.add_parser("traces", help="Inspect recent voice/decision/execution traces")
    p_traces.add_argument("--limit", type=int, default=20, help="Number of recent traces")
    p_traces.add_argument("--json", action="store_true", help="Emit JSON output")
    p_traces.set_defaults(func=cmd_traces)

    p_index = sub.add_parser("index", help="Build/update DeepSeek semantic card cache")
    p_index.add_argument("--force", action="store_true", help="Force re-indexing all items")
    p_index.add_argument("--json", action="store_true", help="Emit JSON output")
    p_index.set_defaults(func=cmd_index)

    p_list = sub.add_parser("list-candidates", help="List live Orca candidates")
    p_list.add_argument("--intent", default="", help="Optional intent to prune candidates for")
    p_list.add_argument("--query", default="", help="Optional query for keyword scoring")
    p_list.add_argument("--limit", type=int, default=25, help="Max candidates")
    p_list.add_argument("--json", action="store_true", help="Emit JSON output")
    p_list.set_defaults(func=cmd_list_candidates)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
