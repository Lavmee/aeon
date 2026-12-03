// The plugin's side of the agent host protocol, against a fake DSH: what it tells the daemon, and
// what it does with the daemon's requests. The frames of the whole exchange are a golden file,
// `fixtures/frames.json`, that the daemon's own test reads as its types.

import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { test } from 'node:test'

import type { HostFrame, HostRequest } from '../src/protocol.ts'
import { type FakeSession, fake, said, summary } from './fakes.ts'

const fixtures = new URL('./fixtures/', import.meta.url)

function sessions(): FakeSession[] {
  return [
    { summary: summary('s1', { running: true, projections: { values: { title: 'Fix the greeting' } } }), events: [0, 1, 2, 3, 4, 5, 6, 7].map(n => said(n, `message ${n}`)), queue: [{ id: 'q1', placement: 'queued' as const, rpcId: 'r7' }] },
    { summary: summary('s2', { updatedAt: 1764600000000 }), events: [] },
    { summary: summary('child', { origin: 'subagent', parentSessionId: 's1' }), events: [] },
    { summary: summary('blank', { blank: true }), events: [] },
    { summary: summary('old'), events: [] },
  ]
}

let next = 100
async function ask(f: ReturnType<typeof fake>, request: HostRequest) {
  const id = next++
  f.link.hear({ type: 'request', id, request })
  return f.link.reply(id)
}

test('a new connection says the hello, the sessions the sidebar shows, the models and the commands', async () => {
  const f = fake(sessions(), ['s2', 's1'], ['old'])
  f.host.start()
  await f.link.connect()
  const [hello] = f.link.of('hello')
  assert.equal(f.link.sent[0]?.type, 'hello', 'the daemon takes nothing before the hello')
  assert.equal(hello?.agent.id, 'dsh')
  assert.deepEqual(
    hello?.agent.modes.map(m => [m.id, m.kind, m.rank]),
    [['read-only', 'other', 0], ['workspace-write', 'other', 1], ['danger-full-access', 'bypass', 3], ['auto', 'auto', 2]],
  )
  const [list] = f.link.of('sessions')
  assert.equal(list?.full, true)
  assert.deepEqual(
    list?.sessions?.map(s => [s.id, s.pinned, s.title]),
    [['s1', 1, 'Fix the greeting'], ['s2', 0, undefined]],
    "a subagent's, a blank and an archived session aren't listed",
  )
  assert.equal(list?.sessions?.[0]?.state?.busy, true)
  assert.equal(f.link.of('models')[0]?.models[0]?.value, 'deepseek-official/deepseek-flash', 'the default comes first')
  assert.deepEqual(f.link.of('commands').map(c => c.cwd), ['/work/demo'])
  f.host.stop()
})

test('a new session is listed once its first turn starts, as DSH lists it', async () => {
  const log = sessions()
  const f = fake(log)
  await f.link.connect()
  const turn = { type: 'turn/start', seq: 1, time: 0, data: {} }
  f.host.event('child', turn)
  await new Promise(resolve => setTimeout(resolve, 5))
  assert.equal(f.link.of('sessions').length, 1, "a subagent's turn lists nothing anew")
  log[3]!.summary = { ...log[3]!.summary, blank: false }
  f.host.event('blank', turn)
  await new Promise(resolve => setTimeout(resolve, 5))
  assert.ok(f.link.of('sessions').at(-1)?.sessions?.some(s => s.id === 'blank'))
})

test('a follow from a line reads back to it, replies, then sends what comes', async () => {
  const f = fake(sessions())
  await f.link.connect()
  const reply = await ask(f, { type: 'follow', follow: 1, session: 's1', from_line: 2 })
  assert.deepEqual(reply.value, { first_line: 2, next_line: 8 })
  const backlog = f.link.of('records').flatMap(r => r.records.map(x => x.line))
  assert.deepEqual(backlog, [2, 3, 4, 5, 6, 7], 'the window and the pages before it, from the line asked')
  const before = f.link.sent.indexOf(reply)
  assert.ok(f.link.sent.findLastIndex(r => r.type === 'records') < before, 'the backlog comes before the reply')
  f.write('s1', said(8, 'live'))
  await new Promise(resolve => setTimeout(resolve, 5))
  assert.deepEqual(f.link.of('records').at(-1)?.records.map(r => r.line), [8])
  f.link.hear({ type: 'unfollow', follow: 1 })
  f.write('s1', said(9, 'after'))
  await new Promise(resolve => setTimeout(resolve, 5))
  assert.deepEqual(f.link.of('records').at(-1)?.records.map(r => r.line), [8], 'nothing after the unfollow')
  assert.equal(f.link.of('follow_ended').length, 0, 'an unfollow ends the follow quietly')
})

test("history is a page before the line, and says where it starts", async () => {
  const f = fake(sessions())
  await f.link.connect()
  const page = (await ask(f, { type: 'history', session: 's1', before_line: 4, limit: 8 })).value as { records: { line: number }[]; from_line: number }
  assert.deepEqual(page.records.map(r => r.line), [2, 3])
  assert.equal(page.from_line, 2)
  const first = (await ask(f, { type: 'history', session: 's1', before_line: 2, limit: 400 })).value as { from_line: number }
  assert.equal(first.from_line, 0, 'the start reached')
})

test("a message runs as DSH's command when DSH has one, and as a prompt otherwise", async () => {
  const f = fake(sessions())
  await f.link.connect()
  await ask(f, { type: 'prompt', session: 's1', message: 'm1', text: '/plan' })
  await ask(f, { type: 'prompt', session: 's1', message: 'm2', text: '/review the diff' })
  await ask(f, { type: 'prompt', session: 's1', message: 'm3', text: 'Now', now: true })
  assert.deepEqual(f.calls.filter(c => c.name !== 'select').map(c => c.name), ['execute', 'prompt', 'prompt'])
  assert.deepEqual(
    f.calls.filter(c => c.name === 'prompt').map(c => c.request as { requestId: string; mode: string }).map(r => [r.requestId, r.mode]),
    [['m2', 'queue'], ['m3', 'steer']],
    "the phone's id is the prompt's, which DSH's queue keeps",
  )
})

test('a waiting message is found by the id the phone gave it', async () => {
  const f = fake(sessions())
  await f.link.connect()
  await ask(f, { type: 'queue', session: 's1', message: 'r7', action: { type: 'edit', text: 'Better words' } })
  assert.deepEqual(f.calls.at(-1)?.request, { sessionId: 's1', itemId: 'q1', action: { kind: 'edit', content: [{ type: 'text', text: 'Better words' }] } })
  const gone = await ask(f, { type: 'queue', session: 's1', message: 'r8', action: { type: 'remove' } })
  assert.ok(gone.error !== undefined, 'a message DSH took already is no longer waiting')
})

test('a mode DSH refuses fails with its words, and a model is checked against the catalog', async () => {
  const f = fake(sessions())
  await f.link.connect()
  assert.equal((await ask(f, { type: 'set_mode', session: 's1', mode: 'yolo' })).error, 'Unknown preset yolo')
  await ask(f, { type: 'set_model', session: 's1', model: 'deepseek-official/deepseek-v4-pro', effort: 'max' })
  assert.deepEqual(f.calls.at(-1)?.request, { provider: 'deepseek-official', model: 'deepseek-v4-pro', reasoningEffort: 'max' })
  const missing = await ask(f, { type: 'set_model', session: 's1', model: 'deepseek-official/gone' })
  assert.ok(missing.error?.includes('gone'))
  const effortless = await ask(f, { type: 'set_model', session: 's1', model: 'deepseek-official/deepseek-flash', effort: 'max' })
  assert.ok(effortless.error !== undefined, 'a model without efforts takes none')
})

test('a session is switched only to a preset it is not in', async () => {
  const f = fake(sessions())
  await f.link.connect()
  await ask(f, { type: 'create', cwd: '/work/new', message: 'm1', text: 'Start', mode: 'workspace-write' })
  await ask(f, { type: 'set_mode', session: 's1', mode: 'workspace-write' })
  assert.deepEqual(f.calls.filter(c => c.name === 'execute'), [], "the preset DSH's settings start it in writes nothing")
  await ask(f, { type: 'set_mode', session: 's1', mode: 'read-only' })
  assert.deepEqual(f.calls.filter(c => c.name === 'execute').map(c => c.request), ['/permission read-only'])
})

test("search names the listed sessions with the words, a subagent's as its parent", async () => {
  const f = fake(sessions())
  await f.link.connect()
  const found = await ask(f, { type: 'search', query: 'greeting' })
  assert.deepEqual(found.value, { sessions: ['s1'] })
})

test('a picture is read by its record and number', async () => {
  const log = sessions()
  log[0]!.events.push({
    type: 'user/message',
    seq: 8,
    time: 1764700000008,
    data: {
      content: [
        { type: 'text', text: 'see' },
        { type: 'image', attachment: { attachmentId: 'a', mediaType: 'image/png', bytes: 1, width: 1, height: 1 } },
        { type: 'image', attachment: { attachmentId: 'b', mediaType: 'image/jpeg', bytes: 1, width: 1, height: 1 } },
      ],
      source: { kind: 'user' },
    },
  })
  const f = fake(log)
  await f.link.connect()
  assert.deepEqual((await ask(f, { type: 'image', session: 's1', line: 8, index: 1 })).value, { media_type: 'image/jpeg', data: 'bytes of b' })
  assert.ok((await ask(f, { type: 'image', session: 's1', line: 8, index: 2 })).error !== undefined)
})

test('the exchange is what the daemon reads', async () => {
  const f = fake(sessions(), ['s1'])
  await f.link.connect()
  f.host.status('s2', true)
  f.host.event('s1', { type: 'assistant/message', seq: 8, time: 0, data: { usage: { inputTokens: 10, cacheReadTokens: 4990 } } })
  f.host.event('s1', { type: 'turn/end', seq: 9, time: 0, data: { reason: { kind: 'error', error: { code: 'RATE_LIMIT', message: 'Slow down' } } } })
  await ask(f, { type: 'follow', follow: 7, session: 's1', tail: 8 })
  await ask(f, { type: 'create', cwd: '/work/new', message: 'm9', text: 'Start', mode: 'read-only' })
  const decided = f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash', reason: 'escalate sandbox to danger-full-access: needs the network' }, async () => 'unavailable')
  const [decision] = f.link.of('decision')
  f.link.hear({ type: 'decide', session: 's1', id: decision!.id, reply: { type: 'allow' } })
  assert.equal(await decided, 'allowed-once')
  const frames = scrub(f.link.sent)
  const golden = new URL('frames.json', fixtures)
  if (process.env.UPDATE) writeFileSync(golden, `${JSON.stringify(frames, null, 2)}\n`)
  assert.deepEqual(frames, JSON.parse(readFileSync(golden, 'utf8')))
})

/** The frames without what changes from run to run: the clock, and the ids made from it. */
function scrub(frames: HostFrame[]): unknown {
  return JSON.parse(
    JSON.stringify(frames, (key, value) => {
      if (key === 'busy_since_ms') return 1764700000000
      if (key === 'id' && typeof value === 'string' && /^[0-9a-z]+-\d+$/.test(value)) return 'decision-1'
      if (key === 'id' && typeof value === 'number') return 1
      return value
    }),
  )
}
