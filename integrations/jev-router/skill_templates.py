"""High-frequency macOS & Orca skill templates for sub-second execution."""
from __future__ import annotations

import re
import shlex
from typing import Any
from urllib.parse import quote_plus

DEFAULT_BROWSER = "Google Chrome"

SITE_ALIASES: dict[str, str] = {
    "github": "https://github.com",
    "b站": "https://www.bilibili.com",
    "bilibili": "https://www.bilibili.com",
    "知乎": "https://www.zhihu.com",
    "youtube": "https://www.youtube.com",
    "油管": "https://www.youtube.com",
    "google": "https://www.google.com",
}

# 中文/口语常用 App 名 → 本机 /Applications 精确名称
APP_ALIASES: dict[str, str] = {
    "浏览器": DEFAULT_BROWSER,
    "谷歌": DEFAULT_BROWSER,
    "谷歌浏览器": DEFAULT_BROWSER,
    "chrome": DEFAULT_BROWSER,
    "google chrome": DEFAULT_BROWSER,
    "safari": "Safari",
    "微信": "WeChat",
    "wechat": "WeChat",
    "飞书": "Lark",
    "lark": "Lark",
    "feishu": "Lark",
    "终端": "Ghostty",
    "ghostty": "Ghostty",
    "terminal": "Terminal",
    "访达": "Finder",
    "finder": "Finder",
    "备忘录": "Notes",
    "notes": "Notes",
    "设置": "System Settings",
    "系统设置": "System Settings",
    "orca": "Orca",
}

_SEARCH_RE = re.compile(
    r"^(?:(?:用|打开一下|打开)?\s*(?:浏览器|谷歌|谷歌浏览器|chrome)?\s*(?:搜一下|搜索一下|搜一搜|搜索|搜|查一下|查)\s*(?:这个|那个)?\s*)(.+)$",
    re.IGNORECASE,
)
_OPEN_URL_RE = re.compile(
    r"^(?:用?(?:浏览器|谷歌|chrome)?\s*(?:打开|访问)\s*)(https?://\S+)$",
    re.IGNORECASE,
)
_LARK_CHAT_RE = re.compile(
    r"^(?:(?:把|打开)?\s*飞书[,，\s]*(?:切换到|切到|找到|看到|找|看|打开)\s*(?:跟|和|与)?\s*)(.+?)(?:的?(?:聊天|对话)(?:窗口|界面)?)?$",
    re.IGNORECASE,
)
_WECHAT_CHAT_RE = re.compile(
    r"^(?:(?:把|打开)?\s*微信[,，\s]*(?:切换到|切到|找到|看到|找|看|打开)\s*(?:跟|和|与)?\s*)(.+?)(?:的?(?:聊天|对话)(?:窗口|界面)?)?$",
    re.IGNORECASE,
)


def _step(cmd: str, desc: str) -> dict[str, str]:
    return {"command": cmd, "description": desc}


def _result(skill_id: str, steps: list[dict[str, str]], summary: str) -> dict[str, Any]:
    return {
        "action": "computer_fallback",
        "tier": 1,
        "intent": "computer_fallback",
        "skill_id": skill_id,
        "intent_confidence": 1.0,
        "target_id": None,
        "target": {"id": skill_id, "kind": "skill_template", "label": summary},
        "confidence": 1.0,
        "threshold": 0.7,
        "steps": steps,
        "params": {"steps": steps},
        "backend": "skill_template",
    }


def _strip_polite_prefix(text: str) -> str:
    s = (text or "").strip().strip(" 。，！？")
    s = re.sub(r"^(?:请?帮我|麻烦|我想|我要|给我)\s*", "", s)
    s = re.sub(r"^(?:把|这个|那个)\s*", "", s)
    s = re.sub(r"^(?:这个|那个)\s*", "", s)
    return s.strip()


def build_skill_steps(skill: str, target: str) -> list[dict[str, str]] | None:
    """Compile a typed semantic desktop slot into deterministic, safe commands."""
    t = (target or "").strip()
    if not t:
        return None
    qt = shlex.quote(t)
    if skill == "lark_chat":
        return [
            _step('open -a "Lark"', "打开并聚焦飞书"),
            _step('orca computer hotkey --app Lark --keys Cmd+k', "聚焦飞书搜索框"),
            _step(f'orca computer type-text --app Lark --text {qt}', f"搜索 {t}"),
            _step('orca computer press-key --app Lark --key Return', f"进入与 {t} 的聊天"),
        ]
    if skill == "wechat_chat":
        return [
            _step('open -a "WeChat"', "打开并聚焦微信"),
            _step('orca computer hotkey --app WeChat --keys Cmd+f', "聚焦微信搜索框"),
            _step(f'orca computer type-text --app WeChat --text {qt}', f"搜索 {t}"),
            _step('orca computer press-key --app WeChat --key Return', f"打开 {t}"),
        ]
    if skill == "browser_search":
        url = f"https://www.google.com/search?q={quote_plus(t)}"
        return [_step(f'open -a "{DEFAULT_BROWSER}" {shlex.quote(url)}', f"用谷歌浏览器搜索: {t}")]
    if skill == "open_app":
        app_name = APP_ALIASES.get(t.lower(), t)
        return [_step(f'open -a {shlex.quote(app_name)}', f"打开并聚焦 {app_name}")]
    return None


def match_fast_skill(query: str) -> dict[str, Any] | None:
    """Match high-frequency desktop/browser/window/volume templates in <1ms."""
    raw_q = (query or "").strip()
    if not raw_q:
        return None
    q = _strip_polite_prefix(raw_q)
    if not q:
        return None
    ql = q.lower()

    # 1. 飞书切换到某人/群聊天（Cmd+K 搜索 -> 输入 -> 回车）
    m_lark = _LARK_CHAT_RE.match(q)
    if m_lark:
        target = re.sub(r"^(?:这个|那个)\s*", "", m_lark.group(1).strip()).strip()
        if target:
            qt = shlex.quote(target)
            return _result(
                "lark_chat",
                [
                    _step('open -a "Lark"', "打开并聚焦飞书"),
                    _step('orca computer hotkey --app Lark --keys Cmd+k', "聚焦飞书搜索框"),
                    _step(f'orca computer type-text --app Lark --text {qt}', f"搜索 {target}"),
                    _step('orca computer press-key --app Lark --key Return', f"进入与 {target} 的聊天"),
                ],
                f"飞书切换到 {target}",
            )

    # 2. 微信切换到指定对话/公众号/文件传输助手
    m_wx = _WECHAT_CHAT_RE.match(q)
    if m_wx:
        target = re.sub(r"^(?:这个|那个)\s*", "", m_wx.group(1).strip()).strip()
        if target:
            qt = shlex.quote(target)
            return _result(
                "wechat_file_helper" if target == "文件传输助手" else "wechat_chat",
                [
                    _step('open -a "WeChat"', "打开并聚焦微信"),
                    _step('orca computer hotkey --app WeChat --keys Cmd+f', "聚焦微信搜索框"),
                    _step(f'orca computer type-text --app WeChat --text {qt}', f"搜索 {target}"),
                    _step('orca computer press-key --app WeChat --key Return', f"打开 {target}"),
                ],
                f"微信切换到 {target}",
            )
    if "文件传输助手" in q and ("微信" in q or "打开" in q or "找" in q or "切" in q):
        return _result(
            "wechat_file_helper",
            [
                _step('open -a "WeChat"', "打开并聚焦微信"),
                _step('orca computer hotkey --app WeChat --keys Cmd+f', "聚焦微信搜索框"),
                _step('orca computer type-text --app WeChat --text 文件传输助手', "输入文件传输助手"),
                _step('orca computer press-key --app WeChat --key Return', "打开文件传输助手对话"),
            ],
            "打开微信并切换到文件传输助手",
        )

    # 2. 用默认谷歌浏览器打开指定 URL
    m_url = _OPEN_URL_RE.match(q)
    if m_url:
        url = m_url.group(1)
        return _result(
            "browser_open_url",
            [_step(f'open -a "{DEFAULT_BROWSER}" {shlex.quote(url)}', f"用谷歌浏览器打开 {url}")],
            f"谷歌浏览器打开 {url}",
        )

    # 3. 用默认谷歌浏览器搜索（必须至少包含“搜/查”关键词）
    if any(k in q for k in ("搜", "查")):
        m_search = _SEARCH_RE.match(q)
        if m_search:
            kw = m_search.group(1).strip()
            if kw:
                encoded = quote_plus(kw)
                url = f"https://www.google.com/search?q={encoded}"
                return _result(
                    "browser_search",
                    [_step(f'open -a "{DEFAULT_BROWSER}" {shlex.quote(url)}', f"用谷歌浏览器搜索: {kw}")],
                    f"谷歌搜索 {kw}",
                )

    # 4. 浏览器新建标签页
    if ql in ("浏览器新建标签", "谷歌新建标签", "新建标签页", "开个新标签"):
        return _result(
            "browser_new_tab",
            [
                _step(f'open -a "{DEFAULT_BROWSER}"', "切到谷歌浏览器并聚焦"),
                _step(f'orca computer hotkey --app "{DEFAULT_BROWSER}" --keys Cmd+t', "新建标签页"),
            ],
            "谷歌浏览器新建标签页",
        )

    # 5. 常用应用 / 常用网站直接打开并聚焦（浏览器默认 Google Chrome）
    for prefix in ("切换到", "切到", "打开", "启动", "open "):
        if ql.startswith(prefix):
            app_key = re.sub(r"^(?:这个|那个)\s*", "", q[len(prefix) :].strip()).strip().lower()
            if app_key in SITE_ALIASES:
                url = SITE_ALIASES[app_key]
                return _result(
                    f"open_site_{app_key}",
                    [_step(f'open -a "{DEFAULT_BROWSER}" {shlex.quote(url)}', f"用谷歌浏览器打开 {app_key}")],
                    f"打开 {app_key}",
                )
            if app_key in APP_ALIASES:
                app_name = APP_ALIASES[app_key]
                return _result(
                    f"open_app_{app_name.lower().replace(' ', '_')}",
                    [_step(f'open -a "{app_name}"', f"打开并聚焦 {app_name}")],
                    f"打开 {app_name}",
                )

    # 6. 窗口分屏 / 最大化（macOS 窗口菜单）
    window_menu_map = {
        ("放左边", "左半屏", "左分屏", "靠左"): ("Left", "窗口移到左半屏"),
        ("放右边", "右半屏", "右分屏", "靠右"): ("Right", "窗口移到右半屏"),
        ("最大化", "铺满", "填满屏幕"): ("Fill", "窗口铺满屏幕"),
        ("居中", "窗口居中"): ("Center", "窗口居中"),
    }
    for triggers, (menu_item, desc) in window_menu_map.items():
        if any(t in q for t in triggers) and ("窗口" in q or "屏幕" in q or "半屏" in q or "分屏" in q or len(q) <= 6):
            script = (
                'tell application "System Events" to tell (first process whose frontmost is true) '
                f'to click menu item "{menu_item}" of menu 1 of (first menu item whose name starts with "Move") '
                'of menu 1 of menu bar item "Window" of menu bar 1'
            )
            return _result(
                f"window_tile_{menu_item.lower()}",
                [_step(f"osascript -e '{script}'", desc)],
                desc,
            )

    # 7. 系统音量控制
    if any(t in q for t in ("静音", "取消静音")):
        muted = "false" if "取消" in q else "true"
        desc = "取消静音" if muted == "false" else "系统静音"
        return _result(
            "volume_mute",
            [_step(f"osascript -e 'set volume output muted {muted}'", desc)],
            desc,
        )
    if any(t in q for t in ("调大音量", "大声点", "音量加", "声音大一点")):
        script = "set volume output volume ((output volume of (get volume settings)) + 15)"
        return _result("volume_up", [_step(f"osascript -e '{script}'", "调大音量")], "调大音量")
    if any(t in q for t in ("调小音量", "小声点", "音量减", "声音小一点")):
        script = "set volume output volume ((output volume of (get volume settings)) - 15)"
        return _result("volume_down", [_step(f"osascript -e '{script}'", "调小音量")], "调小音量")

    return None
