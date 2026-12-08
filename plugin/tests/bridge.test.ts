import type { On } from 'claude-code'
import { type Engine, expect, mock, test } from 'claude-code/testing'

/** What the mod asked the daemon, by path. */
type Asked = { path: string; body: Record<string, unknown> }

/**
 * A desktop session the mod takes part in, with the daemon answering each of its requests by
 * `answer`; what it was asked goes into the list returned.
 */
function session(on: On, answer: (path: string) => unknown): Asked[] {
  mock.env(on, { AEON_HOME: '/aeon' })
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.surfaces', () => ({ value: ['desktop'] as const }))
  on('session.cwd', () => ({ value: '/project' }))
  on('session.id', () => ({ value: 's' }))
  on('ui.toast', () => ({ value: undefined }))
  const asked: Asked[] = []
  on('http.fetch', (_, e) => {
    const path = new URL(e.url).pathname
    asked.push({ path, body: JSON.parse(String(e.init?.body ?? '{}')) as Record<string, unknown> })
    return { value: { status: 200, ok: true, headers: {}, text: JSON.stringify(answer(path) ?? {}) } }
  })
  return asked
}

test('a permission waits for the phone a request at a time', async ($, on) => {
  const clock = mock.clock(on)
  // The phone answers by the third request: Claude Code ends each one after half a minute.
  const permission = [{ pending: 'r1' }, { pending: 'r1' }, { decision: 'allow' }]
  const asked = session(on, path => (path === '/v1/poll' ? { watched: true } : path === '/v1/permission' ? permission.shift() : {}))

  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: true })
  await clock.settle()
  const decided = await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'ls' } })

  expect(decided).toEqual({ decision: { behavior: 'allow' } })
  const requests = asked.filter(a => a.path === '/v1/permission').map(a => a.body)
  expect(requests.length).toBe(3)
  expect(requests[0]).toMatchObject({ session: 's', tool_name: 'Bash', input: { command: 'ls' } })
  expect(typeof requests[0]?.hold_ms).toBe('number')
  for (const again of requests.slice(1)) {
    expect(again).toMatchObject({ session: 's', resume: 'r1' })
    expect(again.tool_name).toBeUndefined()
  }
})

test('a daemon that holds a permission until it is answered is asked once', async ($, on) => {
  const clock = mock.clock(on)
  const asked = session(on, path =>
    path === '/v1/poll' ? { watched: true } : path === '/v1/permission' ? { decision: 'deny', message: 'Not now' } : {},
  )

  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: true })
  await clock.settle()
  const decided = await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'ls' } })

  expect(decided).toEqual({ decision: { behavior: 'deny', message: 'Not now' } })
  expect(asked.filter(a => a.path === '/v1/permission').length).toBe(1)
})

/**
 * A session whose daemon has a message for it, sent now; what the mod told the daemon and what it
 * submitted are returned.
 */
async function sentNow($: Engine, on: On): Promise<{ steers: unknown; submitted: unknown[] }> {
  const clock = mock.clock(on)
  const submitted: unknown[] = []
  on('prompt.submit', (_, e) => {
    submitted.push(e)
    return { text: e.text }
  })
  let polls = 0
  const asked = session(on, path =>
    path === '/v1/poll' && polls++ === 0 ? { commands: [{ kind: 'message', id: 'm1', text: 'Skip the docs', now: true }] } : {},
  )
  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: true })
  await clock.settle()
  return { steers: asked.find(a => a.path === '/v1/poll')?.body.steers, submitted }
}

test('a message sent now goes into the turn under way', async ($, on) => {
  const { steers, submitted } = await sentNow($, on)
  expect(steers).toBe(true)
  expect(submitted[0]).toMatchObject({ text: 'Skip the docs', wait: false })
})

test('the polls say which process this is, and when the session was last used in it', async ($, on) => {
  const clock = mock.clock(on)
  on('turn.start', (_, e) => ({ turnId: e.turnId }))
  const asked = session(on, () => ({}))
  const polled = () => asked.filter(a => a.path === '/v1/poll').map(a => a.body)

  await clock.advance(60_000)
  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: true })
  await clock.settle()
  const opened = polled().at(-1)
  expect(opened?.active_at).toBe(60_000)
  await clock.advance(60_000)
  await $.turn.start({ text: 'Fix it', turnId: 't1' })
  // The next poll, a second after the last.
  await clock.advance(1000)
  await clock.settle()

  expect(polled().at(-1)).toMatchObject({ instance: opened?.instance, active_at: 120_000 })
  const started = asked.find(a => a.path === '/v1/event' && a.body.kind === 'turn_start')
  expect(started?.body.instance).toBe(opened?.instance)
})

test('what a turn waits on at the Mac reaches the phones, and goes with the turn', async ($, on) => {
  const clock = mock.clock(on)
  on('turn.start', (_, e) => ({ turnId: e.turnId }))
  on('turn.complete', () => ({ text: '' }))
  on('session.state', (_, e) => ({ status: e.status }))
  const asked = session(on, () => ({}))

  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: true })
  await clock.settle()
  // Between turns a wait is not the turn's.
  await $.session.state({ status: 'waiting', waitingFor: 'goal proposal' })
  await $.turn.start({ text: 'Fix it', turnId: 't1' })
  await $.session.state({ status: 'waiting', waitingFor: 'permission prompt' })
  await $.session.state({ status: 'busy' })
  await $.session.state({ status: 'waiting', waitingFor: 'dialog open' })
  await $.turn.complete({ answer: '', durationMs: 1, isAborted: false, turnId: 't1', reason: 'answer' })
  await clock.settle()

  const told = asked.filter(a => a.path === '/v1/event' && a.body.kind === 'state').map(a => a.body.waiting_for)
  expect(told).toEqual(['permission prompt', null, 'dialog open', null])
})

test('a session nobody is at the prompt of compacts as the /compact command', async ($, on) => {
  const clock = mock.clock(on)
  // The desktop app runs its sessions through the SDK, with nobody at the prompt.
  const ran: unknown[] = []
  on('command.run', (_, e) => {
    ran.push(e)
    return {}
  })
  let polls = 0
  const asked = session(on, path => (path === '/v1/poll' && polls++ === 0 ? { commands: [{ kind: 'compact', id: 'c1' }] } : {}))

  await $.session.start({ cwd: '/project', surface: 'desktop', isInteractive: false })
  await clock.settle()

  expect(ran[0]).toMatchObject({ command: 'compact' })
  const told = asked.find(a => a.path === '/v1/event' && a.body.kind === 'compacted')
  expect(told?.body).toMatchObject({ session: 's', kind: 'compacted' })
  expect(told?.body.error).toBeUndefined()
})
