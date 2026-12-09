"""Shared configuration, environment loading, and proxy-aware HTTP helpers."""
from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any


def _load_dotenv_file(path: Path) -> None:
    if not path.exists():
        return
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip().strip('"').strip("'")
                os.environ.setdefault(k, v)
    except OSError:
        pass


_EXTRA_ENV = os.environ.get("JEV_ENV_FILE", "").strip()
if _EXTRA_ENV:
    _load_dotenv_file(Path(_EXTRA_ENV))
_load_dotenv_file(Path(__file__).resolve().parent / ".env")

ORCA_BIN = os.environ.get("ORCA_BIN", "/Applications/Orca.app/Contents/Resources/bin/orca")

MAGPIE_URL = os.environ.get("MAGPIE_URL", "http://127.0.0.1:3425/v1/chat/completions")
DEEPSEEK_MODEL = os.environ.get("DEEPSEEK_MODEL", "deepseek/deepseek-flash")

_ENV_CHAIN = os.environ.get("JEV_ROUTER_MODEL_CHAIN", "").strip()
MAGPIE_MODEL_CHAIN: list[str] = (
    [m.strip() for m in _ENV_CHAIN.split(",") if m.strip()]
    if _ENV_CHAIN
    else [
        "deepseek/deepseek-flash",
        "google/models/gemini-flash-lite-latest",
        "opencode-go/deepseek-v4.1-flash",
        "google/models/gemini-flash-latest",
    ]
)

JEV_URL = os.environ.get("JEV_URL", "https://openrouter.ai/api/alpha/decisions")
JEV_MODEL = os.environ.get("JEV_MODEL", "~typesafe/jev-latest")
JEV_PROXY = os.environ.get("HTTP_PROXY_FOR_JEV", os.environ.get("HTTPS_PROXY", ""))
OPENROUTER_API_KEY = os.environ.get("OPENROUTER_API_KEY", "")

MIREMOTE_DIR = Path(
    os.environ.get("MIREMOTE_DIR", str(Path.home() / "Library/Application Support/MiRemote"))
)
CARDS_CACHE_PATH = MIREMOTE_DIR / "orca_cards.json"
INBOX_JSON_PATH = MIREMOTE_DIR / "inbox.json"
INBOX_JSONL_PATH = MIREMOTE_DIR / "inbox.jsonl"

DEFAULT_CONFIDENCE_THRESHOLD = float(os.environ.get("JEV_CONFIDENCE_THRESHOLD", "0.7"))
DEFAULT_HOST = os.environ.get("JEV_ROUTER_HOST", "127.0.0.1")
DEFAULT_PORT = int(os.environ.get("JEV_ROUTER_PORT", "18462"))

PIKA_BOT_ID = os.environ.get("PIKA_BOT_ID", "")
PIKA_BOT_NAME = os.environ.get("PIKA_BOT_NAME", "pika")


def post_json(
    url: str,
    payload: dict[str, Any],
    headers: dict[str, str] | None = None,
    proxy: str | None = None,
    timeout: int = 30,
) -> tuple[dict[str, Any], float]:
    """POST JSON payload. When proxy is None, explicitly bypasses all env proxies."""
    req = urllib.request.Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", **(headers or {})},
        method="POST",
    )
    proxy_handler = (
        urllib.request.ProxyHandler({"http": proxy, "https": proxy})
        if proxy
        else urllib.request.ProxyHandler({})
    )
    opener = urllib.request.build_opener(proxy_handler)
    t0 = time.perf_counter()
    with opener.open(req, timeout=timeout) as resp:
        body = resp.read().decode("utf-8")
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return json.loads(body), elapsed_ms


def call_magpie_model(
    model: str,
    messages: list[dict[str, str]],
    *,
    temperature: float = 0.0,
    json_mode: bool = False,
    timeout: int = 25,
) -> str:
    """Call a specific model on local Magpie gateway, bypassing any system HTTP proxy."""
    payload: dict[str, Any] = {
        "model": model,
        "temperature": temperature,
        "messages": messages,
    }
    if json_mode:
        payload["response_format"] = {"type": "json_object"}
    out, _ = post_json(MAGPIE_URL, payload, headers={}, proxy=None, timeout=timeout)
    choices = out.get("choices") or []
    if not choices:
        raise ValueError(f"Empty choices from {model}: {out}")
    content = (choices[0].get("message", {}).get("content") or "").strip()
    if not content:
        raise ValueError(f"Empty content from {model}")
    return content


def call_magpie_chain(
    messages: list[dict[str, str]],
    *,
    model_chain: list[str] | None = None,
    temperature: float = 0.0,
    json_mode: bool = False,
    timeout: int = 25,
    model_caller: Any | None = None,
) -> tuple[str, str]:
    """Try Magpie models in priority order (OpenCode -> Gemini -> DeepSeek).

    Returns (content, model_used).
    """
    chain = model_chain or MAGPIE_MODEL_CHAIN
    caller = model_caller or call_magpie_model
    errors: list[str] = []
    for model in chain:
        try:
            raw = caller(
                model,
                messages,
                temperature=temperature,
                json_mode=json_mode,
                timeout=timeout,
            )
            if json_mode:
                parsed = json.loads(strip_json_fences(raw))
                if not isinstance(parsed, dict):
                    raise ValueError(f"Expected JSON object, got {type(parsed).__name__}")
            return raw, model
        except Exception as exc:
            errors.append(f"{model}: {type(exc).__name__}: {exc}")
            continue
    raise RuntimeError("All Magpie models failed: " + " | ".join(errors))


def call_deepseek(
    messages: list[dict[str, str]],
    *,
    temperature: float = 0.0,
    json_mode: bool = False,
    timeout: int = 30,
) -> str:
    """Call local Magpie gateway (using fallback chain starting at OpenCode/Gemini/DeepSeek)."""
    content, _ = call_magpie_chain(
        messages,
        temperature=temperature,
        json_mode=json_mode,
        timeout=timeout,
    )
    return content


def strip_json_fences(raw: str) -> str:
    """Strip markdown ```json ... ``` fences if present."""
    cleaned = raw.strip()
    if cleaned.startswith("```"):
        parts = cleaned.split("```")
        cleaned = parts[1] if len(parts) > 1 else cleaned
        if cleaned.lower().startswith("json"):
            cleaned = cleaned[4:]
    return cleaned.strip()
