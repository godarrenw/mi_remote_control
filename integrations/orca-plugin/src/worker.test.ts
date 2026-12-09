import { mkdtempSync, rmSync } from 'node:fs'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { assert, mountWorker, test } from 'orca/testing'
import * as main from './worker'

function startMockSocketServer(): Promise<{
  socketPath: string
  lines: string[]
  close: () => Promise<void>
}> {
  const dir = mkdtempSync(join(tmpdir(), 'miremote-orca-test-'))
  const socketPath = join(dir, 'events.sock')
  const lines: string[] = []

  const server = createServer((conn) => {
    let buf = ''
    conn.setEncoding('utf8')
    conn.on('data', (chunk) => {
      buf += chunk
    })
    conn.on('end', () => {
      for (const line of buf.split('\n')) {
        if (line.trim()) {
          lines.push(line)
        }
      }
    })
  })

  return new Promise((resolve, reject) => {
    server.once('error', reject)
    server.listen(socketPath, () => {
      resolve({
        socketPath,
        lines,
        close: () =>
          new Promise((res) => {
            server.close(() => {
              rmSync(dir, { recursive: true, force: true })
              res()
            })
          })
      })
    })
  })
}

async function waitForLines(lines: string[], expectedCount: number): Promise<void> {
  const deadline = Date.now() + 2000
  while (lines.length < expectedCount && Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 15))
  }
}

test('forwards waiting/blocked/done and ignores working', async () => {
  const server = await startMockSocketServer()
  const prevSock = process.env.MIREMOTE_EVENTS_SOCK
  process.env.MIREMOTE_EVENTS_SOCK = server.socketPath

  const worker = await mountWorker(main)
  try {
    await worker.emit('workspace.created', {
      workspaceId: 'ws-1',
      workspaceListId: 'identity:ws-1',
      kind: 'worktree',
      path: '/tmp/repo',
      branch: 'feat/test'
    })

    await worker.emit('workspace.changed', {
      context: {
        workspaceId: 'ws-1',
        branch: 'feat/test',
        displayName: 'Test Workspace',
        terminals: [{ id: 'term-1', title: 'Claude Code' }]
      }
    })

    // working should not emit anything to events.sock
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-1',
      paneKey: 'pane-1',
      terminalId: 'term-1',
      title: 'Claude Code',
      state: 'working',
      receivedAt: Date.now(),
      sessionId: 'sess-1'
    })

    // waiting -> waiting_approval
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-1',
      paneKey: 'pane-1',
      terminalId: 'term-1',
      title: 'Claude Code',
      state: 'waiting',
      receivedAt: Date.now(),
      sessionId: 'sess-1'
    })

    // blocked -> waiting_approval
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-1',
      paneKey: 'pane-2',
      terminalId: 'term-2',
      title: 'Codex',
      state: 'blocked',
      receivedAt: Date.now(),
      sessionId: 'sess-2'
    })

    // done -> agent_done
    await worker.emit('agent.status.changed', {
      workspaceId: 'ws-1',
      paneKey: 'pane-1',
      terminalId: 'term-1',
      title: 'Claude Code',
      state: 'done',
      receivedAt: Date.now(),
      sessionId: 'sess-1'
    })

    await worker.emit('workspace.removed', {
      workspaceId: 'ws-1',
      workspaceListId: 'identity:ws-1',
      kind: 'worktree',
      path: '/tmp/repo'
    })

    await waitForLines(server.lines, 3)
    assert.equal(server.lines.length, 3)

    const first = JSON.parse(server.lines[0])
    assert.equal(first.event, 'waiting_approval')
    assert.equal(first.source, 'orca')
    assert.equal(first.session, 'pane-1')
    assert.equal(first.cwd, 'ws-1')
    assert.equal(first.workspaceId, 'ws-1')
    assert.equal(first.paneKey, 'pane-1')
    assert.equal(first.terminalId, 'term-1')
    assert.equal(first.sessionId, 'sess-1')
    assert.equal(first.title, 'Claude Code')
    assert.match(first.message, /Claude Code/)
    assert.match(first.message, /pane=pane-1/)

    const second = JSON.parse(server.lines[1])
    assert.equal(second.event, 'waiting_approval')
    assert.equal(second.session, 'pane-2')

    const third = JSON.parse(server.lines[2])
    assert.equal(third.event, 'agent_done')
    assert.equal(third.session, 'pane-1')
  } finally {
    await worker.deactivate()
    if (prevSock === undefined) {
      delete process.env.MIREMOTE_EVENTS_SOCK
    } else {
      process.env.MIREMOTE_EVENTS_SOCK = prevSock
    }
    await server.close()
  }
})

test('handles missing socket gracefully without throwing', async () => {
  const prevSock = process.env.MIREMOTE_EVENTS_SOCK
  process.env.MIREMOTE_EVENTS_SOCK = join(tmpdir(), `missing-${Date.now()}.sock`)

  const worker = await mountWorker(main)
  try {
    await worker.emit('agent.status.changed', {
      workspaceId: null,
      paneKey: 'pane-missing',
      state: 'waiting',
      receivedAt: Date.now()
    })
    assert.ok(worker.logs.some((line) => line.includes('miremote socket write failed')))
  } finally {
    await worker.deactivate()
    if (prevSock === undefined) {
      delete process.env.MIREMOTE_EVENTS_SOCK
    } else {
      process.env.MIREMOTE_EVENTS_SOCK = prevSock
    }
  }
})
