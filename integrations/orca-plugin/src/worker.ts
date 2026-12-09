import { createConnection } from 'node:net'
import { homedir } from 'node:os'
import { join } from 'node:path'
import type { Disposable, OrcaWorkerApi, PluginEvents } from 'orca/worker'

export type MiRemoteEventKind = 'waiting_approval' | 'agent_needs_input' | 'agent_done'

export interface MiRemoteEventPayload {
  event: MiRemoteEventKind
  source: 'orca'
  session: string
  cwd: string
  message: string
  workspaceId?: string | null
  workspaceListId?: string
  paneKey?: string
  terminalId?: string
  sessionId?: string
  title?: string
  state?: PluginEvents['agent.status.changed']['state']
}

interface WorkspaceInfo {
  workspaceId: string
  workspaceListId?: string
  path?: string
  branch?: string
  displayName?: string
  kind?: 'worktree' | 'folder'
}

const SOCKET_TIMEOUT_MS = 2000

export function defaultSocketPath(): string {
  return (
    process.env.MIREMOTE_EVENTS_SOCK ||
    join(homedir(), 'Library', 'Application Support', 'MiRemote', 'events.sock')
  )
}

export function mapAgentState(
  state: PluginEvents['agent.status.changed']['state']
): MiRemoteEventKind | null {
  switch (state) {
    case 'waiting':
    case 'blocked':
      return 'waiting_approval'
    case 'done':
      return 'agent_done'
    case 'working':
      return null
  }
}

export function buildMiRemotePayload(
  payload: PluginEvents['agent.status.changed'],
  workspace?: WorkspaceInfo
): MiRemoteEventPayload | null {
  const event = mapAgentState(payload.state)
  if (!event) {
    return null
  }

  const workspaceId = payload.workspaceId ?? payload.workspaceListId ?? ''
  const session = payload.paneKey || payload.sessionId || ''
  const headline =
    payload.title?.trim() ||
    workspace?.displayName?.trim() ||
    (event === 'waiting_approval' ? 'Agent waiting for approval' : 'Agent finished')

  const meta: string[] = []
  if (payload.workspaceId) meta.push(`workspace=${payload.workspaceId}`)
  if (payload.paneKey) meta.push(`pane=${payload.paneKey}`)
  if (payload.terminalId) meta.push(`terminal=${payload.terminalId}`)
  if (payload.sessionId) meta.push(`session=${payload.sessionId}`)

  const message = meta.length > 0 ? `${headline} (${meta.join(', ')})` : headline

  return {
    event,
    source: 'orca',
    session,
    cwd: workspaceId,
    message,
    workspaceId: payload.workspaceId,
    ...(payload.workspaceListId ? { workspaceListId: payload.workspaceListId } : {}),
    paneKey: payload.paneKey,
    ...(payload.terminalId ? { terminalId: payload.terminalId } : {}),
    ...(payload.sessionId ? { sessionId: payload.sessionId } : {}),
    ...(payload.title ? { title: payload.title } : {}),
    state: payload.state
  }
}

export function sendToMiRemoteSocket(
  socketPath: string,
  payload: MiRemoteEventPayload,
  onError?: (err: Error) => void
): Promise<boolean> {
  return new Promise((resolve) => {
    let settled = false
    const finish = (ok: boolean) => {
      if (settled) return
      settled = true
      resolve(ok)
    }

    const line = `${JSON.stringify(payload)}\n`
    const socket = createConnection(socketPath)
    socket.setTimeout(SOCKET_TIMEOUT_MS)

    socket.on('connect', () => {
      socket.end(line, () => finish(true))
    })

    socket.on('timeout', () => {
      socket.destroy()
      onError?.(new Error(`timeout writing to ${socketPath}`))
      finish(false)
    })

    socket.on('error', (err: Error) => {
      socket.destroy()
      onError?.(err)
      finish(false)
    })
  })
}

const disposables: Disposable[] = []

export default function activate(orca: OrcaWorkerApi): void {
  const workspaces = new Map<string, WorkspaceInfo>()
  let lastSocketErrorLogAt = 0

  const logSocketError = (err: Error) => {
    const now = Date.now()
    // Rate-limit socket error logs (e.g. when MiRemote is not running).
    if (now - lastSocketErrorLogAt > 30_000) {
      lastSocketErrorLogAt = now
      orca.log(`miremote socket write failed: ${err.message}`)
    }
  }

  disposables.push(
    orca.events.on('workspace.created', (payload) => {
      workspaces.set(payload.workspaceId, {
        workspaceId: payload.workspaceId,
        workspaceListId: payload.workspaceListId,
        path: payload.path,
        branch: payload.branch,
        kind: payload.kind
      })
      if (payload.workspaceListId) {
        workspaces.set(payload.workspaceListId, {
          workspaceId: payload.workspaceId,
          workspaceListId: payload.workspaceListId,
          path: payload.path,
          branch: payload.branch,
          kind: payload.kind
        })
      }
      orca.log(`workspace.created: ${payload.workspaceId} (${payload.branch || payload.kind})`)
    })
  )

  disposables.push(
    orca.events.on('workspace.removed', (payload) => {
      workspaces.delete(payload.workspaceId)
      if (payload.workspaceListId) {
        workspaces.delete(payload.workspaceListId)
      }
      orca.log(`workspace.removed: ${payload.workspaceId}`)
    })
  )

  disposables.push(
    orca.events.on('workspace.changed', (payload) => {
      const ctx = payload.context
      if (!ctx?.workspaceId) {
        return
      }
      const existing = workspaces.get(ctx.workspaceId)
      workspaces.set(ctx.workspaceId, {
        ...existing,
        workspaceId: ctx.workspaceId,
        branch: ctx.branch,
        displayName: ctx.displayName
      })
      orca.log(`workspace.changed: ${ctx.workspaceId} (${ctx.displayName})`)
    })
  )

  disposables.push(
    orca.events.on('agent.status.changed', async (payload) => {
      const workspace =
        (payload.workspaceId ? workspaces.get(payload.workspaceId) : undefined) ??
        (payload.workspaceListId ? workspaces.get(payload.workspaceListId) : undefined)
      const wire = buildMiRemotePayload(payload, workspace)
      if (!wire) {
        return
      }
      const socketPath = defaultSocketPath()
      await sendToMiRemoteSocket(socketPath, wire, logSocketError)
    })
  )
}

export async function deactivate(): Promise<void> {
  while (disposables.length > 0) {
    disposables.pop()?.dispose()
  }
}
