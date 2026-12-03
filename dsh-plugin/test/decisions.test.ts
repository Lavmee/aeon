// A decision goes to the phones and DSH's window at once, and the first answer counts.

import assert from 'node:assert/strict'
import { test } from 'node:test'

import type { ApprovalRequest, QuestionsRequest } from '../src/dsh.ts'
import { type FakeSession, fake, summary } from './fakes.ts'

const SESSIONS: FakeSession[] = [{ summary: summary('s1'), events: [] }]

async function connected() {
  const f = fake(SESSIONS)
  await f.link.connect()
  return f
}

/** Lets the plugin's promises run. */
const settle = () => new Promise(resolve => setTimeout(resolve, 1))

test("a phone's answer is DSH's, and takes the window's card down", async () => {
  const f = await connected()
  let card: AbortSignal | undefined
  f.window = (_name, request) => {
    card = request.signal
    return new Promise(() => {})
  }
  const outcome = f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash', callId: 'c1' }, async () => 'unavailable')
  const [decision] = f.link.of('decision')
  assert.equal(decision?.beside, true, "DSH's window shows it too")
  f.link.hear({ type: 'decide', session: 's1', id: decision!.id, reply: { type: 'deny' } })
  assert.equal(await outcome, 'rejected')
  assert.equal(card?.aborted, true, "the window's dispatch is aborted, which closes its card")
  assert.equal(f.link.of('settled').length, 0, 'the daemon has the answer it gave')
})

test("the window's answer is DSH's, and the phones' card goes", async () => {
  const f = await connected()
  let answer!: (outcome: string) => void
  f.window = () => new Promise(resolve => (answer = resolve))
  const outcome = f.host.decisions.approval({}, { agent: f.agent, toolName: 'edit' }, async () => 'unavailable')
  const [decision] = f.link.of('decision')
  answer('allowed-once')
  assert.equal(await outcome, 'allowed-once')
  assert.deepEqual(f.link.of('settled'), [{ type: 'settled', session: 's1', id: decision!.id }])
  f.link.hear({ type: 'decide', session: 's1', id: decision!.id, reply: { type: 'deny' } })
  await settle()
  assert.equal(await outcome, 'allowed-once', 'a late reply changes nothing')
})

test("the plugin's listener hands its own dispatch on to the window", async () => {
  const f = await connected()
  let window = false
  // The plugin's listener is the first of the waterfall it dispatches again.
  f.window = (_name, request) =>
    f.host.decisions.approval({}, request as ApprovalRequest, async () => {
      window = true
      return 'allowed-once'
    })
  const outcome = f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash' }, async () => 'unavailable')
  assert.equal(await outcome, 'allowed-once')
  assert.equal(window, true)
  assert.equal(f.link.of('decision').length, 1, 'one decision for the phones, not one per dispatch')
})

test('without the daemon, DSH asks at its window alone', async () => {
  const f = fake(SESSIONS)
  const outcome = await f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash' }, async () => 'allowed-once')
  assert.equal(outcome, 'allowed-once')
  assert.equal(f.link.sent.length, 0)
})

test('a turn that ends takes the decision back from the phones', async () => {
  const f = await connected()
  const turn = new AbortController()
  const outcome = f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash', signal: turn.signal }, async () => 'unavailable')
  const [decision] = f.link.of('decision')
  turn.abort()
  assert.equal(await outcome, 'cancelled')
  assert.deepEqual(f.link.of('settled'), [{ type: 'settled', session: 's1', id: decision!.id }])
})

test('decisions still waiting are said again to a daemon that connected again', async () => {
  const f = await connected()
  void f.host.decisions.approval({}, { agent: f.agent, toolName: 'bash' }, async () => 'unavailable')
  f.link.sent.length = 0
  await f.link.connect()
  assert.equal(f.link.of('decision').length, 1)
})

function questions(f: ReturnType<typeof fake>): QuestionsRequest {
  return {
    agent: f.agent,
    questions: [
      { id: 'q1', question: 'Which runner?', options: [{ label: 'node' }, { label: 'vitest' }] },
      { id: 'q2', question: 'Also?', multiSelect: true, options: [{ label: 'Lint' }, { label: 'Types' }] },
      { id: 'q3', question: 'Skip me?' },
    ],
  }
}

test("the phone's answers go back by each question's id", async () => {
  const f = await connected()
  const answer = f.host.decisions.questions({}, questions(f), async () => ({ answers: [] }))
  const [decision] = f.link.of('decision')
  assert.equal(decision?.ask.kind, 'questions')
  assert.equal(decision?.tool.kind, 'question')
  f.link.hear({
    type: 'decide',
    session: 's1',
    id: decision!.id,
    reply: {
      type: 'answers',
      answers: [
        { question: 'Which runner?', picked: ['node'], text: 'bun' },
        { question: 'Also?', picked: ['Lint'], text: 'docs' },
      ],
    },
  })
  assert.deepEqual(await answer, {
    answers: [
      { id: 'q1', selected: [], custom: 'bun' },
      { id: 'q2', selected: ['Lint'], custom: 'docs' },
      { id: 'q3', selected: [] },
    ],
  })
})

test('questions the phone dismisses are dismissed as DSH dismisses them', async () => {
  const f = await connected()
  const answer = f.host.decisions.questions({}, questions(f), async () => ({ answers: [] }))
  const [decision] = f.link.of('decision')
  f.link.hear({ type: 'decide', session: 's1', id: decision!.id, reply: { type: 'deny' } })
  await assert.rejects(answer, { name: 'UserQuestionError', code: 'ASK_CANCELLED' })
})

test('a plan is approved by its approving option, and revised by the other with the words', async () => {
  const f = await connected()
  const plan = (): QuestionsRequest => ({
    agent: f.agent,
    questions: [
      {
        id: 'plan-review',
        question: 'Approve this plan and leave plan mode?',
        detail: '# Plan\n1. Fix',
        options: [{ label: 'Approve' }, { label: 'Keep planning' }],
        intent: { kind: 'plan-review', approve: 'Approve', callId: 'call_plan' },
      },
    ],
  })
  const approved = f.host.decisions.questions({}, plan(), async () => ({ answers: [] }))
  const [first] = f.link.of('decision')
  assert.deepEqual([first?.ask.kind, first?.call, first?.tool.kind], ['plan', 'call_plan', 'plan'])
  f.link.hear({ type: 'decide', session: 's1', id: first!.id, reply: { type: 'approve' } })
  assert.deepEqual(await approved, { answers: [{ id: 'plan-review', selected: ['Approve'] }] })

  const revised = f.host.decisions.questions({}, plan(), async () => ({ answers: [] }))
  const second = f.link.of('decision').at(-1)
  f.link.hear({ type: 'decide', session: 's1', id: second!.id, reply: { type: 'revise', message: 'Smaller steps' } })
  assert.deepEqual(await revised, { answers: [{ id: 'plan-review', selected: ['Keep planning'], custom: 'Smaller steps' }] })
})
