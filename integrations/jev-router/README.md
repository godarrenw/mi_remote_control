# jev-router

Local intent router, state collector, safety-checked executor, and trace logger for MiRemote voice & command routing.

## Architecture

- `server.py` — Lightweight local HTTP server (`127.0.0.1:18462` by default) exposing `GET /health`, `GET /inbox`, `POST /index`, and `POST /route` with 15-second TTL state caching (`get_cached_state`).
- `decision_tree.py` — Multi-tier MECE routing (`route_query`):
  - Tier 1: Fast skill templates (`skill_templates.py`) & explicit escalation
  - Tier 2/3: Orca workspace/bot/inbox routing via JEV (`OpenRouter`) or local Magpie LLM chain (`MAGPIE_MODEL_CHAIN`)
  - Tier 4: macOS desktop automation fallback (`computer_fallback`)
  - Tier 5: Pika bot escalation
- `executor.py` — Validates and executes routed decisions (`validate_computer_command`, `execute_decision`), blocking dangerous commands and requiring confirmation for risky ones.
- `state_collector.py` & `card_indexer.py` — Collects Orca worktree/project/bot/terminal/inbox state and maintains content-hash-cached cards (`orca_cards.json`).
- `trace_logger.py` — Append-only JSONL trace logger (`jev_traces.jsonl`) for post-hoc replay (`append_trace`, `read_traces`, `summarize_state`).
- `cli.py` — Command-line interface for routing queries, inspecting state, and viewing traces.

## Configuration

Copy `.env.example` to `.env` in this directory (or export environment variables):

| Variable | Default | Description |
| --- | --- | --- |
| `JEV_ROUTER_HOST` | `127.0.0.1` | Bind host for `server.py` |
| `JEV_ROUTER_PORT` | `18462` | Bind port for `server.py` |
| `JEV_CONFIDENCE_THRESHOLD` | `0.7` | Minimum confidence before disambiguation |
| `MAGPIE_URL` | `http://127.0.0.1:3425/v1/chat/completions` | Local Magpie chat completions endpoint |
| `DEEPSEEK_MODEL` | `deepseek/deepseek-flash` | Default DeepSeek model identifier |
| `JEV_ROUTER_MODEL_CHAIN` | `deepseek/deepseek-flash,google/models/gemini-flash-lite-latest,opencode-go/deepseek-v4.1-flash,google/models/gemini-flash-latest` | Comma-separated fallback chain populating `MAGPIE_MODEL_CHAIN` |
| `OPENROUTER_API_KEY` | `""` | OpenRouter API key for `JEV_URL` |
| `JEV_URL` | `https://openrouter.ai/api/alpha/decisions` | JEV decision API endpoint |
| `JEV_MODEL` | `~typesafe/jev-latest` | JEV model identifier |
| `HTTP_PROXY_FOR_JEV` | `http://127.0.0.1:6152` | HTTP/HTTPS proxy used only for `JEV_URL` (local Magpie calls bypass proxies) |
| `ORCA_BIN` | `/Applications/Orca.app/Contents/Resources/bin/orca` | Path to Orca CLI binary |
| `MIREMOTE_DIR` | `~/Library/Application Support/MiRemote` | Directory for `orca_cards.json`, `inbox.json`, `inbox.jsonl`, `jev_traces.jsonl` |
| `PIKA_BOT_ID` | `fe2d2827-5f62-466a-8626-48c15a1d5a5b` | Default Tier 5 escalation bot ID |
| `PIKA_BOT_NAME` | `pika` | Default Tier 5 escalation bot name |

## Usage

Start the HTTP server:

```bash
python3 integrations/jev-router/server.py
```

Run unit tests:

```bash
python3 integrations/jev-router/test_router.py
```
