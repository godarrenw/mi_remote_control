"""Orca CLI command executor and safe computer-use fallback."""
from __future__ import annotations

import json
import re
import shlex
import subprocess
import time
from typing import Any, Callable

from config import ORCA_BIN, PIKA_BOT_ID, PIKA_BOT_NAME, call_deepseek, strip_json_fences

CommandRunner = Callable[[list[str]], dict[str, Any]]
ComputerLLM = Callable[[str], str]

_SHELL_INJECTION_RE = re.compile(r"([;&|`\n\r]|\$\(|>>?)")
_DANGEROUS_TOKENS_RE = re.compile(
    r"(?:^|\s)(?:rm|sudo|mkfs|dd|chmod|chown|killall|pkill|shutdown|reboot|diskutil|curl|wget|sh|bash|zsh|python\d*|eval|exec)(?:\s|$)",
    re.IGNORECASE,
)
_OSASCRIPT_SHELL_RE = re.compile(r"do\s+shell\s+script", re.IGNORECASE)

_SAFE_READONLY_CMDS = {"sw_vers", "uname", "date", "uptime"}
_RISKY_ORCA_COMPUTER_SUBCMDS = {
    "click",
    "perform-secondary-action",
    "scroll",
    "drag",
    "type-text",
    "press-key",
    "hotkey",
    "paste-text",
    "set-value",
}


def default_command_runner(argv: list[str], timeout: int = 20) -> dict[str, Any]:
    """Run a whitelisted argv command with shell=False."""
    proc = subprocess.run(
        argv,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    stdout = proc.stdout.strip()
    stderr = proc.stderr.strip()
    parsed: Any = None
    if stdout.startswith("{") or stdout.startswith("["):
        try:
            parsed = json.loads(stdout)
        except Exception:
            parsed = None
    return {
        "ok": proc.returncode == 0,
        "returncode": proc.returncode,
        "argv": argv,
        "result": parsed if parsed is not None else stdout,
        "stderr": stderr,
    }


def validate_computer_command(cmd: str) -> tuple[bool, str, bool]:
    """Validate a generated computer-use command.

    Returns (allowed, reason, risky).
    """
    raw = (cmd or "").strip()
    if not raw:
        return False, "empty command", False

    if _SHELL_INJECTION_RE.search(raw):
        return False, "blocked shell chaining or redirection operator", False

    if _DANGEROUS_TOKENS_RE.search(raw):
        return False, "blocked dangerous system command", False

    if _OSASCRIPT_SHELL_RE.search(raw):
        return False, "blocked 'do shell script' inside osascript", False

    try:
        tokens = shlex.split(raw)
    except ValueError as exc:
        return False, f"invalid shell quoting: {exc}", False

    if not tokens:
        return False, "empty parsed command", False

    head = tokens[0]
    if head in ("orca", ORCA_BIN):
        if len(tokens) < 3 or tokens[1] != "computer":
            return False, "only 'orca computer <subcmd>' is allowed", False
        subcmd = tokens[2]
        risky = subcmd in _RISKY_ORCA_COMPUTER_SUBCMDS
        return True, "allowed orca computer command", risky

    if head == "open":
        if len(tokens) == 3 and tokens[1] == "-a":
            return True, "allowed 'open -a' app launch", False
        if len(tokens) == 4 and tokens[1] == "-a" and tokens[3].startswith(("http://", "https://")):
            return True, "allowed 'open -a' app launch with URL", False
        return False, "only 'open -a <AppName> [http(s)://URL]' is allowed for open", False

    if head == "osascript":
        if len(tokens) >= 3 and tokens[1] == "-e":
            return True, "allowed 'osascript -e' UI automation", True
        return False, "only 'osascript -e <script>' is allowed for osascript", False

    if head == "shortcuts":
        if len(tokens) >= 2 and tokens[1] == "list":
            return True, "allowed 'shortcuts list'", False
        if len(tokens) >= 3 and tokens[1] == "run":
            return True, "allowed 'shortcuts run'", True
        return False, "only 'shortcuts list' or 'shortcuts run <name>' is allowed", False

    if head in _SAFE_READONLY_CMDS:
        return True, f"allowed read-only '{head}'", False

    if head == "pmset" and len(tokens) >= 2 and tokens[1] == "-g":
        return True, "allowed read-only 'pmset -g'", False

    if head == "defaults" and len(tokens) >= 2 and tokens[1] == "read":
        return True, "allowed read-only 'defaults read'", False

    return False, f"command prefix '{head}' is not in whitelist", False


def _default_computer_llm(user_text: str) -> str:
    prompt = (
        "你是 macOS 桌面控制命令生成器。根据用户需求生成一条安全、单行的命令。\n"
        "只允许以下三种格式之一：\n"
        "1. orca computer <subcommand> [options]  (可用子命令: list-apps, launch-app, list-windows, get-app-state, click, type-text, press-key, hotkey)\n"
        "2. open -a \"<AppName>\"\n"
        "3. osascript -e '<AppleScript>'\n"
        "严禁使用管道、分号、&&、rm、sudo 或 do shell script。\n"
        "只输出 JSON：{\"command\": \"...\", \"reason\": \"...\"}\n\n"
        f"用户需求: {user_text}"
    )
    raw = call_deepseek([{"role": "user", "content": prompt}], temperature=0.0, json_mode=True, timeout=20)
    parsed = json.loads(strip_json_fences(raw))
    return str(parsed.get("command") or "").strip()


def _normalize_orca_argv(tokens: list[str]) -> list[str]:
    if tokens and tokens[0] == "orca":
        return [ORCA_BIN, *tokens[1:]]
    return tokens


def execute_decision(
    decision: dict[str, Any],
    *,
    confirm: bool = False,
    dry_run: bool = False,
    runner: CommandRunner | None = None,
    computer_llm: ComputerLLM | None = None,
) -> dict[str, Any]:
    """Execute a routed decision from decision_tree.route_query()."""
    action = decision.get("action")
    if action == "disambiguate":
        return {"ok": True, "action": "disambiguate", "decision": decision}

    run = runner or default_command_runner
    intent = decision.get("intent", "")
    target_id = decision.get("target_id", "")
    target = decision.get("target") or {}
    params = decision.get("params") or {}

    argv: list[str] | None = None

    if intent in ("jump_pending", "jump_recent_done", "jump_worktree"):
        if target.get("kind") == "terminal":
            argv = [ORCA_BIN, "terminal", "switch", "--terminal", target_id, "--json"]
        else:
            wt_selector = (
                target_id
                if target_id.startswith(("id:", "path:", "name:", "branch:", "identity:", "folder:"))
                else (f"id:{target_id}" if "::" in target_id else f"name:{target_id}")
            )
            argv = [ORCA_BIN, "worktree", "activate", "--worktree", wt_selector, "--json"]

    elif intent == "open_bot_chat":
        bot_name = params.get("bot") or target.get("bot_name") or ""
        if not bot_name and " · " in (target.get("label") or ""):
            bot_name = target["label"].split(" · ", 1)[0].strip()
        argv = [ORCA_BIN, "bot", "chats", "open", "--chat", target_id]
        if bot_name:
            argv.extend(["--bot", bot_name])
        argv.extend(["--focus", "--json"])

    elif intent == "open_changed_files":
        argv = [ORCA_BIN, "file", "open-changed", "--worktree", target_id, "--focus", "--json"]

    elif intent == "send_to_agent":
        text = params.get("text") or ""
        argv = [ORCA_BIN, "terminal", "send", "--terminal", target_id, "--text", text, "--enter", "--json"]

    elif intent == "create_worktree_or_agent":
        agent = params.get("agent") or "codex"
        text = params.get("text") or ""
        if target.get("kind") == "worktree":
            argv = [
                ORCA_BIN,
                "agent",
                "launch",
                "--agent",
                agent,
                "--worktree",
                target_id,
                "--prompt",
                text,
                "--focus",
                "--json",
            ]
        else:
            name = params.get("name") or "task"
            argv = [
                ORCA_BIN,
                "worktree",
                "create",
                "--name",
                name,
                "--project",
                target_id,
                "--no-parent",
                "--agent",
                agent,
                "--prompt",
                text,
                "--activate",
                "--json",
            ]

    elif intent == "escalate_pika" or action == "escalate_pika":
        bot_name = params.get("bot") or PIKA_BOT_NAME
        text = params.get("text") or ""
        subject = params.get("subject") or f"MiRemote 升级任务: {text[:36]}"
        argv = [
            ORCA_BIN,
            "orchestration",
            "send",
            "--to",
            f"bot:{bot_name}",
            "--type",
            "handoff",
            "--chat",
            "new",
            "--subject",
            subject,
            "--body",
            text,
            "--json",
        ]
        if dry_run:
            return {
                "ok": True,
                "action": "dry_run",
                "tier": 5,
                "bot": bot_name,
                "bot_id": PIKA_BOT_ID,
                "argv": argv,
            }
        if not confirm:
            return {
                "ok": True,
                "action": "confirm_required",
                "tier": 5,
                "risky": True,
                "bot": bot_name,
                "bot_id": PIKA_BOT_ID,
                "subject": subject,
                "body": text,
                "argv": argv,
                "reason": "Tier 5 escalation to pika requires confirmation (--confirm)",
            }
        res = run(argv)
        res["tier"] = 5
        res["bot"] = bot_name
        return res

    elif intent == "computer_fallback" or action == "computer_fallback":
        user_text = params.get("text") or ""
        raw_steps = decision.get("steps") or params.get("steps") or []

        if raw_steps:
            cmds = [
                {
                    "command": str(s.get("command") or "").strip(),
                    "description": str(s.get("description") or "").strip(),
                }
                for s in raw_steps
                if isinstance(s, dict) and str(s.get("command") or "").strip()
            ]
        else:
            llm = computer_llm or _default_computer_llm
            try:
                cmd = llm(user_text)
            except Exception as exc:
                return execute_decision(
                    {
                        "action": "escalate_pika",
                        "tier": 5,
                        "intent": "escalate_pika",
                        "params": {
                            "bot": PIKA_BOT_NAME,
                            "subject": f"MiRemote 桌面兜底升级: {user_text[:30]}",
                            "text": f"{user_text}\n\n[computer_fallback_error: {exc}]",
                        },
                    },
                    confirm=confirm,
                    dry_run=dry_run,
                    runner=run,
                    computer_llm=computer_llm,
                )
            cmds = [{"command": cmd, "description": user_text}]

        validated_steps: list[dict[str, Any]] = []
        any_risky = False
        for step in cmds:
            cmd = step["command"]
            allowed, reason, risky = validate_computer_command(cmd)
            if not allowed:
                return {
                    "ok": False,
                    "action": "blocked",
                    "tier": 4,
                    "blocked": True,
                    "command": cmd,
                    "reason": reason,
                }
            if risky:
                any_risky = True
            validated_steps.append(
                {
                    "command": cmd,
                    "description": step["description"],
                    "argv": _normalize_orca_argv(shlex.split(cmd)),
                    "risky": risky,
                    "reason": reason,
                }
            )

        if any_risky and not confirm:
            return {
                "ok": True,
                "action": "confirm_required",
                "tier": 4,
                "risky": True,
                "command": validated_steps[0]["command"] if len(validated_steps) == 1 else None,
                "steps": validated_steps,
                "reason": "One or more desktop steps require confirmation",
            }

        if dry_run:
            return {
                "ok": True,
                "action": "dry_run",
                "tier": 4,
                "argv": validated_steps[0]["argv"] if len(validated_steps) == 1 else None,
                "command": validated_steps[0]["command"] if len(validated_steps) == 1 else None,
                "steps": validated_steps,
                "risky": any_risky,
            }

        if len(validated_steps) == 1:
            res = run(validated_steps[0]["argv"])
            res["tier"] = 4
            return res

        step_results: list[dict[str, Any]] = []
        all_ok = True
        for idx, st in enumerate(validated_steps):
            argv_step = st["argv"]
            res = run(argv_step)
            step_results.append({"command": st["command"], "description": st["description"], **res})
            if not res.get("ok", False):
                all_ok = False
                break
            # 多步桌面操作留出焦点切换与搜索框渲染窗口，避免按键抢跑
            if idx < len(validated_steps) - 1:
                if argv_step[0] == "open":
                    time.sleep(0.35)
                elif len(argv_step) >= 3 and argv_step[1] == "computer":
                    sub = argv_step[2]
                    if sub == "hotkey":
                        time.sleep(0.25)
                    elif sub == "type-text":
                        time.sleep(0.35)
        return {
            "ok": all_ok,
            "action": "executed",
            "tier": 4,
            "steps": step_results,
        }

    else:
        # MECE guarantee: any unknown intent escalates to Tier 5 rather than dead-ending
        text = params.get("text") or json.dumps(decision, ensure_ascii=False)
        return execute_decision(
            {
                "action": "escalate_pika",
                "tier": 5,
                "intent": "escalate_pika",
                "params": {
                    "bot": PIKA_BOT_NAME,
                    "subject": f"MiRemote 未知意图升级: {intent}",
                    "text": text,
                },
            },
            confirm=confirm,
            dry_run=dry_run,
            runner=run,
            computer_llm=computer_llm,
        )

    if dry_run:
        return {"ok": True, "action": "dry_run", "argv": argv}
    res = run(argv)
    if res.get("ok") and intent in (
        "jump_pending",
        "jump_recent_done",
        "jump_worktree",
        "open_bot_chat",
        "open_changed_files",
        "create_worktree_or_agent",
    ):
        run(["open", "-a", "Orca"])
    return res
