# MiRemote Bridge (`local.miremote-bridge`)

Orca `trusted-worker` plugin that subscribes to Orca's `agent.status.changed`, `workspace.created`, `workspace.removed`, and `workspace.changed` events and forwards actionable agent status updates to MiRemote's local Unix domain socket (`~/Library/Application Support/MiRemote/events.sock`).

## Event Mapping

| Orca `agent.status.changed` `state` | MiRemote `event` | Notes |
| --- | --- | --- |
| `waiting` / `blocked` | `waiting_approval` | Includes `workspaceId`, `paneKey`, `terminalId`, `sessionId`, `title` |
| `done` | `agent_done` | Clears pending item for the matching `session` (`paneKey`) |
| `working` | *(ignored)* | Not sent to `events.sock` |

## Validate & Test

```bash
./install.sh
```

Or manually:

```bash
orca plugin validate .
orca plugin test .
orca plugin inspect .
```

## Register & Approve in Orca

Because this plugin uses the `trusted-worker` execution profile with `agent:read` and `workspace:read` capabilities, Orca requires explicit approval using the consent fingerprint printed by `orca plugin validate` / `orca plugin inspect`:

```bash
orca plugin system on
orca plugin install ./integrations/orca-plugin --approve <fingerprint>
orca plugin enable local.miremote-bridge --approve <fingerprint>
```

For local development without installing:

```bash
orca plugin dev load ./integrations/orca-plugin --approve <fingerprint>
```
