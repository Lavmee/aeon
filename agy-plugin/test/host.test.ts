// The plugin's side of the agent host protocol against a fake Antigravity backend, plus
// verification of the PreInvocation cancel hook script and golden `fixtures/frames.json`.

import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

import { LiveAntigravity, type AntigravityBackend, type Conversation, type ConversationMetadata } from '../src/antigravity.ts'
import type { BridgeEvents, Link } from '../src/bridge.ts'
import { parseModels } from '../src/catalog.ts'
import { Host } from '../src/host.ts'
import type { DaemonFrame, HostFrame, HostRequest, ModelOption } from '../src/protocol.ts'
import { type Card, type Interaction, waitingCards } from '../src/questions.ts'
import type { TranscriptEntry } from '../src/timeline.ts'

const fixtures = new URL('./fixtures/', import.meta.url)

class FakeLink implements Link {
  readonly sent: HostFrame[] = []
  nextId = 1
  open = false
  events!: BridgeEvents

  start(): void {}
  stop(): void {}
  reconnect(): void {}
  connected(): boolean {
    return this.open
  }
  send(frame: HostFrame): void {
    if (this.open) this.sent.push(frame)
  }
  async connect(): Promise<void> {
    this.open = true
    await this.events.connected()
  }
  hear(frame: DaemonFrame): void {
    this.events.heard(frame)
  }
  of<T extends HostFrame['type']>(type: T): Extract<HostFrame, { type: T }>[] {
    return this.sent.filter((f): f is Extract<HostFrame, { type: T }> => f.type === type)
  }
  async reply(id: number): Promise<Extract<HostFrame, { type: 'reply' }>> {
    for (let i = 0; i < 100; i++) {
      const reply = this.of('reply').find(r => r.id === id)
      if (reply !== undefined) return reply
      await new Promise(resolve => setTimeout(resolve, 1))
    }
    throw new Error(`no reply to ${id}`)
  }
}

class FakeBackend implements AntigravityBackend {
  conversations: Conversation[] = []
  metadata = new Map<string, ConversationMetadata>()
  transcripts = new Map<string, TranscriptEntry[]>()
  watchers = new Map<string, Set<() => void>>()
  sentMessages: { id: string; text: string; model?: string }[] = []
  createdRequests: { projectId: string; model?: string; prompt: string }[] = []
  cards: Card[] = []
  interactions: Interaction[] = []
  cancelMarkers = new Set<string>()
  models: ModelOption[] = parseModels(`
gemini-4-neon-high  Gemini 4 Neon (High)
gemini-4-neon-low   Gemini 4 Neon (Low)
claude-opus-5-5-high  Claude Opus 5.5 (High)
`)

  appVersion(): string {
    return 'hub-2.39.0'
  }
  pluginVersion(): string {
    return '0.1.2'
  }
  async listConversations(): Promise<Conversation[]> {
    return this.conversations
  }
  async getConversation(id: string): Promise<Conversation> {
    const conv = this.conversations.find(c => c.id === id)
    if (!conv) throw new Error(`missing ${id}`)
    return conv
  }
  async projectFor(cwd: string, known: ReadonlyMap<string, string>): Promise<string> {
    if (cwd === '/work/demo/sub' && known.get('proj-1') === '/work/demo') return 'proj-1'
    if (cwd === '/work/unrelated') throw new Error('Permission denied')
    return 'new-project'
  }
  async createConversation(opts: { projectId: string; model?: string; prompt: string }): Promise<Conversation> {
    this.createdRequests.push(opts)
    const conv: Conversation = {
      id: `conv-created-${this.createdRequests.length}`,
      metadata: { createTime: '2026-12-11T12:00:00Z', projectId: opts.projectId },
      state: { summary: opts.prompt, runState: 'RUN_STATE_RUNNING', updateTime: '2026-12-11T12:00:00Z' },
    }
    this.conversations.unshift(conv)
    return conv
  }
  async getMetadata(id: string): Promise<ConversationMetadata> {
    return this.metadata.get(id) ?? {}
  }
  async sendMessage(id: string, text: string, model?: string): Promise<void> {
    this.sentMessages.push({ id, text, ...(model === undefined ? {} : { model }) })
    if (text === '/compact') {
      const conv = this.conversations.find(c => c.id === id)
      if (conv?.state) conv.state.runState = 'RUN_STATE_IDLE'
    }
  }
  async waitingQuestions(session: string): Promise<Card[]> {
    return session === 's1' ? this.cards : []
  }
  async answerQuestions(session: string, interaction: Interaction): Promise<void> {
    assert.equal(session, 's1')
    this.interactions.push(interaction)
    this.cards = []
  }
  async listModels(): Promise<ModelOption[]> {
    return this.models
  }
  async readTranscript(id: string): Promise<TranscriptEntry[]> {
    return this.transcripts.get(id) ?? []
  }
  watchTranscript(id: string, onChange: () => void): () => void {
    let set = this.watchers.get(id)
    if (!set) {
      set = new Set()
      this.watchers.set(id, set)
    }
    set.add(onChange)
    return () => set?.delete(onChange)
  }
  async writeCancelMarker(id: string): Promise<void> {
    this.cancelMarkers.add(id)
  }
  async clearCancelMarker(id: string): Promise<void> {
    this.cancelMarkers.delete(id)
  }
  async readImage(uri: string): Promise<{ media_type: string; data: string }> {
    return { media_type: 'image/png', data: `base64:${uri}` }
  }
  append(id: string, entry: TranscriptEntry): void {
    const list = this.transcripts.get(id) ?? []
    list.push(entry)
    this.transcripts.set(id, list)
    for (const cb of this.watchers.get(id) ?? []) cb()
  }
}

function setup() {
  const backend = new FakeBackend()
  backend.conversations = [
    {
      id: 's1',
      metadata: { createTime: '2026-12-11T10:00:00Z', projectId: 'proj-1' },
      annotations: { title: 'Fix bug', pinned: true },
      state: { summary: 'Fix bug', runState: 'RUN_STATE_RUNNING', updateTime: '2026-12-11T10:05:00Z' },
    },
    {
      id: 's2',
      metadata: { createTime: '2026-12-11T09:00:00Z', projectId: 'proj-1' },
      state: { summary: 'Old work', runState: 'RUN_STATE_IDLE', updateTime: '2026-12-11T09:10:00Z' },
    },
    {
      id: 'child',
      metadata: { createTime: '2026-12-11T10:01:00Z', projectId: 'proj-1', parentConversationId: 's1' },
      state: { runState: 'RUN_STATE_IDLE' },
    },
    {
      id: 'archived',
      metadata: { createTime: '2026-12-11T08:00:00Z', projectId: 'proj-1' },
      annotations: { archived: true },
      state: { runState: 'RUN_STATE_IDLE' },
    },
  ]
  backend.metadata.set('s1', { cwd: '/work/demo', projectId: 'proj-1' })
  backend.metadata.set('s2', { cwd: '/work/demo', projectId: 'proj-1' })
  backend.transcripts.set('s1', [
    { step_index: 0, source: 'USER_EXPLICIT', type: 'USER_INPUT', content: '<USER_REQUEST>\nHello\n</USER_REQUEST>' },
    {
      step_index: 1,
      source: 'MODEL',
      type: 'PLANNER_RESPONSE',
      model: 'gemini-4-neon-high',
      input_tokens: 1000,
      cache_read_tokens: 500,
      content: 'Looking into it.',
      media: [{ mime_type: 'image/png', uri: 'file:///work/demo/pic.png' }],
    },
    { step_index: 2, source: 'USER_EXPLICIT', type: 'USER_INPUT', content: '<USER_REQUEST>\nSecond message\n</USER_REQUEST>' },
  ])

  const link = new FakeLink()
  const log = { info() {}, warn() {} }
  const host = new Host(backend, log, events => {
    link.events = events
    return link
  })
  return { backend, link, host }
}

async function ask(link: FakeLink, request: HostRequest) {
  const id = link.nextId++
  link.hear({ type: 'request', id, request })
  return link.reply(id)
}

test('hello, full session list, models and commands are sent on connect', async () => {
  const { link, host } = setup()
  host.start()
  await link.connect()

  const [hello] = link.of('hello')
  assert.equal(link.sent[0]?.type, 'hello')
  assert.equal(hello?.agent.id, 'antigravity')
  assert.deepEqual(hello?.agent.modes, [])
  assert.equal(hello?.agent.workspaces, true)
  assert.deepEqual(hello?.launch, { type: 'mac_app', bundle_id: 'com.google.antigravity' })

  const [list] = link.of('sessions')
  assert.equal(list?.full, true)
  assert.deepEqual(
    list?.sessions?.map(s => [s.id, s.cwd, s.pinned, s.state?.busy]),
    [
      ['s1', '/work/demo', 0, true],
      ['s2', '/work/demo', undefined, undefined],
    ],
  )
  assert.equal(link.of('models')[0]?.models[0]?.value, 'default')
  assert.deepEqual(link.of('commands').map(c => c.cwd), ['/work/demo'])
  host.stop()
})

test('Orchestrator stays selected through worker steps and a reconnect until the user switches', async () => {
  const { backend, link } = setup()
  backend.models = parseModels('')
  function selection(from: string, to: string): TranscriptEntry {
    return {
      type: 'USER_INPUT',
      source: 'USER_EXPLICIT',
      content: '<USER_REQUEST>Go</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\n' +
        `The user changed setting \`Model Selection\` from ${from} to ${to}. No need to comment.\n</USER_SETTINGS_CHANGE>`,
    }
  }
  const orchestrator = 'gemini-pro-orchestrator-neon'
  backend.transcripts.set('s1', [selection('None', 'Orchestrator (Neon)')])
  await link.connect()
  const settings = () => link.of('sessions').at(-1)?.sessions?.find(s => s.id === 's1')?.state?.settings
  assert.deepEqual(settings(), { model: orchestrator })
  assert.equal(link.of('models')[0]?.models.find(m => m.value === orchestrator)?.display_name, 'Orchestrator (Neon)')

  await ask(link, { type: 'follow', follow: 7, session: 's1' })
  backend.append('s1', { type: 'PLANNER_RESPONSE', model: orchestrator })
  backend.append('s1', { type: 'PLANNER_RESPONSE', model: 'gemini-flash-worker-agy' })
  await new Promise(resolve => setTimeout(resolve, 0))
  assert.equal(link.of('records').at(-1)?.records.at(-1)?.line, 2)
  await ask(link, { type: 'set_model', session: 's1' })
  assert.deepEqual(link.of('state').at(-1)?.state.settings, { model: orchestrator })
  link.events.lost()
  await link.connect()
  assert.deepEqual(settings(), { model: orchestrator })

  backend.append('s1', { type: 'USER_INPUT', content: 'Continue' })
  backend.append('s1', { type: 'PLANNER_RESPONSE', model: 'gemini-flash-worker-agy' })
  await link.connect()
  assert.deepEqual(settings(), { model: orchestrator })

  backend.append('s1', selection('Orchestrator (Neon)', 'Gemini Neon (High)'))
  backend.append('s1', { type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-high' })
  backend.append('s1', { type: 'PLANNER_RESPONSE', model: 'gemini-helium-high' })
  await link.connect()
  assert.deepEqual(settings(), { model: 'gemini-4-neon', effort: 'high' })
})

test('a desktop selection in the catalog takes precedence over the first step and its effort', async () => {
  const { backend, link } = setup()
  backend.transcripts.set('s1', [
    {
      type: 'USER_INPUT',
      content: '<USER_REQUEST>Go</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\n' +
        'The user changed setting `Model Selection` from None to Claude Opus 5.5 (High).\n</USER_SETTINGS_CHANGE>',
    },
    { type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-low', input_tokens: 2000 },
  ])
  await link.connect()
  assert.deepEqual(link.of('sessions')[0]?.sessions?.[0]?.state?.settings, { model: 'claude-opus-5-5', effort: 'high' })
  assert.equal(link.of('context')[0]?.window, 200_000)
})

test('follow sends backlog before reply, streams new lines, and stops on unfollow', async () => {
  const { backend, link, host } = setup()
  await link.connect()

  const reply = await ask(link, { type: 'follow', follow: 7, session: 's1', from_line: 1 })
  assert.deepEqual(reply.value, { first_line: 1, next_line: 3 })
  const backlog = link.of('records').flatMap(r => r.records.map(x => x.line))
  assert.deepEqual(backlog, [1, 2])
  assert.ok(link.sent.findLastIndex(r => r.type === 'records') < link.sent.indexOf(reply))

  backend.append('s1', {
    step_index: 3,
    source: 'MODEL',
    type: 'PLANNER_RESPONSE',
    model: 'gemini-4-neon-high',
    input_tokens: 2000,
    content: 'Done',
  })
  await new Promise(resolve => setTimeout(resolve, 10))
  assert.deepEqual(link.of('records').at(-1)?.records.map(r => r.line), [3])

  link.hear({ type: 'unfollow', follow: 7 })
  backend.append('s1', { step_index: 4, source: 'MODEL', type: 'PLANNER_RESPONSE', content: 'After' })
  await new Promise(resolve => setTimeout(resolve, 10))
  assert.deepEqual(link.of('records').at(-1)?.records.map(r => r.line), [3])
})

test('history, image, search, set_model, prompt, create, cancel, compact and unsupported errors work', async () => {
  const { backend, link, host } = setup()
  backend.cards = cards
  await link.connect()
  backend.cards = []

  const page = (await ask(link, { type: 'history', session: 's1', before_line: 2, limit: 1 })).value as {
    records: { line: number }[]
    from_line: number
  }
  assert.deepEqual(page.records.map(r => r.line), [1])
  assert.equal(page.from_line, 1)

  const img = (await ask(link, { type: 'image', session: 's1', line: 1, index: 0 })).value as {
    media_type: string
    data: string
  }
  assert.deepEqual(img, { media_type: 'image/png', data: 'base64:file:///work/demo/pic.png' })

  const hits = (await ask(link, { type: 'search', query: 'Looking', session: 's1' })).value as {
    messages: { session_id: string; line: number; role: string }[]
  }
  assert.equal(hits.messages.length, 1)
  assert.equal(hits.messages[0]?.line, 1)
  assert.equal(hits.messages[0]?.role, 'assistant')

  await ask(link, { type: 'set_model', session: 's1', model: 'gemini-4-neon', effort: 'low' })
  await ask(link, { type: 'prompt', session: 's1', message: 'm1', text: 'Next step' })
  assert.deepEqual(backend.sentMessages.at(-1), { id: 's1', text: 'Next step', model: 'gemini-4-neon-low' })

  const created = await ask(link, {
    type: 'create',
    cwd: '/work/demo/sub',
    message: 'm0',
    text: 'Start here',
    model: 'claude-opus-5-5',
    effort: 'high',
  })
  assert.deepEqual(created.value, { session: 'conv-created-1' })
  assert.deepEqual(backend.createdRequests[0], {
    projectId: 'proj-1',
    model: 'claude-opus-5-5-high',
    prompt: 'Start here',
  })

  const unknownCreate = await ask(link, {
    type: 'create',
    cwd: '/work/unrelated',
    message: 'm9',
    text: 'Fail',
  })
  assert.equal(unknownCreate.error, 'Permission denied')
  assert.equal(backend.createdRequests.length, 1)

  await ask(link, { type: 'cancel', session: 's1' })
  assert.ok(backend.cancelMarkers.has('s1'))

  await ask(link, { type: 'compact', session: 's1' })
  assert.equal(backend.sentMessages.at(-1)?.text, '/compact')

  const badMode = await ask(link, { type: 'set_mode', session: 's1', mode: 'auto' })
  assert.ok(badMode.error !== undefined)
  const badQueue = await ask(link, { type: 'queue', session: 's1', message: 'm1', action: { type: 'remove' } })
  assert.ok(badQueue.error !== undefined)

  assert.equal(link.of('decision').length, 1)
  assert.equal(link.of('settled')[0]?.id, link.of('decision')[0]?.id)

  // Verify golden frames written in `fixtures/frames.json` match aeon_proto::host::HostFrame.
  const frames = scrub(link.sent)
  const golden = new URL('frames.json', fixtures)
  if (process.env.UPDATE) writeFileSync(golden, `${JSON.stringify(frames, null, 2)}\n`)
  assert.deepEqual(frames, JSON.parse(readFileSync(golden, 'utf8')))
})

function scrub(frames: HostFrame[]): unknown {
  return JSON.parse(
    JSON.stringify(frames, (key, value) => {
      if (key === 'busy_since_ms' || key === 'compacting_since_ms') return 1796990000000
      return value
    }),
  )
}

test('pre-invocation.sh terminates only when cancel marker exists and removes it', () => {
  const dir = mkdtempSync(join(tmpdir(), 'aeon-agy-hook-'))
  const script = fileURLToPath(new URL('../scripts/pre-invocation.sh', import.meta.url))
  try {
    const clean = execFileSync('sh', [script], {
      input: JSON.stringify({ conversationId: 'conv-42', invocationNum: 0 }),
      encoding: 'utf8',
      env: { ...process.env, AEON_AGY_CANCEL_DIR: dir },
    })
    assert.deepEqual(JSON.parse(clean), {})

    mkdirSync(dir, { recursive: true })
    const marker = join(dir, 'conv-42')
    writeFileSync(marker, '1\n')
    const stopped = execFileSync('sh', [script], {
      input: JSON.stringify({ conversationId: 'conv-42', invocationNum: 1 }),
      encoding: 'utf8',
      env: { ...process.env, AEON_AGY_CANCEL_DIR: dir },
    })
    assert.deepEqual(JSON.parse(stopped), {
      injectSteps: [{ errorMessage: { userMessage: 'Stopped from Aeon.' } }],
      terminationBehavior: 'terminate',
    })
    assert.equal(existsSync(marker), false)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

const questions = [
  { question: 'Where?', options: [{ id: 'b', text: 'Mac' }, { id: 'a', text: 'Phone' }], isMultiSelect: true },
  { question: 'When?' },
  { question: 'Commit?', options: [{ id: '42', text: 'No' }] },
]
const waiting = {
  type: 'CORTEX_STEP_TYPE_ASK_QUESTION',
  status: 'CORTEX_STEP_STATUS_WAITING',
  metadata: {
    toolCall: { id: 'ask' },
    sourceTrajectoryStepInfo: { trajectoryId: 'trajectory', cascadeId: 's1', stepIndex: 941 },
  },
  requestedInteraction: { askQuestion: { questions } },
}
const planner = { plannerResponse: { toolCalls: [{ id: 'edit', name: 'edit_file' }, { id: 'ask', name: 'ask_question' }] } }
const cards = waitingCards('s1', 939, [planner, {}, waiting])

test('only the waiting call of this conversation gets a card, even alongside another tool', () => {
  assert.deepEqual(cards, [{ trajectoryId: 'trajectory', stepIndex: 941, questions, call: 's939-1' }])
  assert.deepEqual(waitingCards('s2', 939, [planner, waiting]), [])
  assert.deepEqual(waitingCards('s1', 939, [planner, { ...waiting, status: 'CORTEX_STEP_STATUS_DONE' }]), [])
  assert.deepEqual(waitingCards('s1', 939, [planner, {
    ...waiting, requestedInteraction: { askQuestion: { questions: [questions[0]!, questions[0]!] } },
  }]), [])
})

test('answers use live option ids in question order and leave omitted questions skipped', async () => {
  const { backend, link } = setup()
  backend.cards = cards
  await link.connect()
  const { id } = link.of('decision')[0]!
  const reply: DaemonFrame = {
    type: 'decide', session: 's1', id, reply: { type: 'answers', answers: [
      { question: 'Commit?', picked: ['No'] },
      { question: 'Where?', picked: ['Phone', 'Mac'], text: 'Also tablet' },
    ] },
  }
  link.hear({ ...reply, session: 's2' })
  link.hear(reply)
  link.hear(reply)
  await link.connect()
  assert.deepEqual(backend.interactions, [{
    trajectoryId: 'trajectory', stepIndex: 941,
    askQuestion: { responses: [
      { ...questions[0], selectedOptionIds: ['a', 'b'], writeInResponse: 'Also tablet' },
      { ...questions[1], skipped: true },
      { ...questions[2], selectedOptionIds: ['42'] },
    ] },
  }])
  assert.deepEqual(link.of('settled'), [{ type: 'settled', session: 's1', id }])
  assert.equal(backend.sentMessages.length, 0)
})

test('passing leaves the desktop card open, reconnect offers it again and stale answers do nothing', async () => {
  const { backend, link } = setup()
  backend.cards = cards
  await link.connect()
  const { id } = link.of('decision')[0]!
  link.hear({ type: 'decide', session: 's1', id, reply: { type: 'pass' } })
  await link.connect()
  assert.equal(link.of('decision').length, 1)
  link.events.lost()
  await link.connect()
  const fresh = link.of('decision')[1]!
  backend.cards = []
  link.hear({ type: 'decide', session: 's1', id: fresh.id, reply: { type: 'deny' } })
  await link.connect()
  assert.deepEqual(backend.interactions, [])
  assert.equal(link.of('settled').at(-1)?.id, fresh.id)
})

test('a rejected reply can be retried and skipping every question answers only that card', async () => {
  const { backend, link } = setup()
  backend.cards = cards
  await link.connect()
  const { id } = link.of('decision')[0]!
  link.hear({ type: 'decide', session: 's1', id, reply: {
    type: 'answers', answers: [{ question: 'Commit?', picked: ['Unknown'] }],
  } })
  await link.connect()
  assert.deepEqual(backend.interactions, [])
  link.hear({ type: 'decide', session: 's1', id: link.of('decision')[1]!.id, reply: { type: 'deny' } })
  await link.connect()
  assert.deepEqual(backend.interactions[0]?.askQuestion.responses, questions.map(q => ({ ...q, skipped: true })))
})

test('the plugin reads past a long parallel result and sends the interaction to the language server', async () => {
  const root = mkdtempSync(join(tmpdir(), 'aeon-agy-questions-'))
  const dir = join(root, 'brain', 's1', '.system_generated', 'logs')
  const env = process.env as { [key: string]: string | undefined }
  const original = { ...env }
  const fetch = globalThis.fetch
  const settings = {
    ANTIGRAVITY_APP_DATA_DIR: root,
    ANTIGRAVITY_LS_ADDRESS: 'localhost:1234',
    ANTIGRAVITY_CSRF_TOKEN: 'test',
  }
  try {
    Object.assign(env, settings)
    mkdirSync(dir, { recursive: true })
    const file = join(dir, 'transcript.jsonl')
    const transcript = [
      { type: 'PLANNER_RESPONSE', step_index: 939, tool_calls: [{ name: 'edit_file' }, { name: 'ask_question' }] },
      { type: 'GENERIC', step_index: 940, content: 'x'.repeat(40_000) },
    ].map(e => JSON.stringify(e)).join('\n')
    writeFileSync(file, transcript)
    const requests: unknown[] = []
    globalThis.fetch = async (url, init) => {
      requests.push([String(url), JSON.parse(String(init?.body))])
      return Response.json({ steps: [planner, {}, waiting] })
    }
    const backend = new LiveAntigravity()
    assert.deepEqual(await backend.waitingQuestions('s1'), cards)
    const answer = { trajectoryId: 'trajectory', stepIndex: 941, askQuestion: { responses: [] } }
    await backend.answerQuestions('s1', answer)
    writeFileSync(file, transcript + '\n{"type":"USER_INPUT"}\n')
    assert.deepEqual(await backend.waitingQuestions('s1'), [])
    const service = 'http://localhost:1234/exa.language_server_pb.LanguageServerService/'
    assert.deepEqual(requests, [
      [service + 'GetCascadeTrajectorySteps', { cascadeId: 's1', stepOffset: 939 }],
      [service + 'HandleCascadeUserInteraction', { cascadeId: 's1', interaction: answer }],
    ])
  } finally {
    globalThis.fetch = fetch
    for (const key of Object.keys(settings)) {
      if (original[key] === undefined) delete env[key]
      else env[key] = original[key]
    }
    rmSync(root, { recursive: true, force: true })
  }
})
