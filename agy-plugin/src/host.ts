// Antigravity sessions served to aeond over agents.sock: the plugin's side of the agent host
// protocol.

import { homedir } from 'node:os'
import { resolve } from 'node:path'

import type { AntigravityBackend, Conversation } from './antigravity.ts'
import type { BridgeEvents, Link, Logger } from './bridge.ts'
import {
  BUNDLE_ID,
  NAME,
  ORCHESTRATOR,
  agentInfo,
  defaultCommands,
  resolveModelId,
  splitModelId,
  windowForModel,
} from './catalog.ts'
import type { DaemonFrame, HostFrame, HostRequest, HostSession, MessageHit, ModelOption, Record, SessionState, Settings } from './protocol.ts'
import { PROTOCOL } from './protocol.ts'
import { type Card, decision, interaction } from './questions.ts'
import { Translator, cleanUserInput, imagesOf } from './timeline.ts'

/** Polling cadence for conversation list and runState updates from ConversationService. */
const LIST_EVERY = 3_000
/** Records per frame of a follow's backlog. */
const BATCH = 200
/** Maximum time to wait for `/compact` to return to idle. */
const COMPACT_WAIT_MS = 5 * 60_000
const COMPACT_POLL_MS = 1_500

interface FollowState {
  session: string
  translator: Translator
  sent: number
  stopWatch: () => void
  flushing: boolean
  pendingFlush: boolean
}

interface SessionExtra {
  cwd?: string
  projectId?: string
  busySince?: number
  compactingSince?: number
  lastError?: string
  lastModel?: string
  lastTokens?: number
  overrideModel?: string
  overrideEffort?: string
}

interface PendingQuestion {
  session: string
  card: Card
  answered: boolean
}

export class Host {
  private readonly backend: AntigravityBackend
  private readonly log: Logger
  private readonly bridge: Link

  private readonly listed = new Map<string, HostSession>()
  private readonly extras = new Map<string, SessionExtra>()
  private readonly projectCwds = new Map<string, string>()
  private readonly follows = new Map<number, FollowState>()
  private readonly questions = new Map<string, PendingQuestion>()
  private nextQuestion = 1
  private models: ModelOption[] = []
  private readonly announcedCommandCwds = new Set<string>()
  private pollTimer?: ReturnType<typeof setInterval>
  private refreshInFlight?: Promise<void>

  constructor(backend: AntigravityBackend, log: Logger, connect: (events: BridgeEvents) => Link) {
    this.backend = backend
    this.log = log
    this.bridge = connect({
      connected: () => this.hello(),
      heard: frame => this.heard(frame),
      lost: () => this.endFollows(),
    })
  }

  start(): void {
    this.bridge.start()
    this.pollTimer = setInterval(() => {
      if (this.bridge.connected()) void this.refreshList(false).catch(e => this.warn('list poll failed', e))
    }, LIST_EVERY)
  }

  stop(): void {
    clearInterval(this.pollTimer)
    this.endFollows()
    this.bridge.stop()
  }

  private endFollows(): void {
    this.questions.clear()
    for (const f of this.follows.values()) f.stopWatch()
    this.follows.clear()
  }

  private async hello(): Promise<void> {
    this.announcedCommandCwds.clear()
    this.send({
      type: 'hello',
      agent: agentInfo(),
      version: this.backend.appVersion(),
      plugin: this.backend.pluginVersion(),
      protocol: PROTOCOL,
      launch: { type: 'mac_app', bundle_id: BUNDLE_ID },
    })
    this.models = await this.backend.listModels()
    await this.refreshList(true)
    if (this.announcedCommandCwds.size === 0) {
      const fallback = homedir()
      this.announcedCommandCwds.add(fallback)
      this.send({ type: 'commands', cwd: fallback, commands: defaultCommands() })
    }
    for (const [id, extra] of this.extras.entries()) {
      if (this.listed.has(id) && extra.lastTokens !== undefined) {
        this.emitContext(id, extra.lastTokens, extra.overrideModel ?? extra.lastModel)
      }
    }
  }

  private async refreshList(full: boolean): Promise<void> {
    if (this.refreshInFlight) {
      await this.refreshInFlight
      if (!full) return
    }
    const work = this.doRefreshList(full)
    this.refreshInFlight = work
    try {
      await work
    } finally {
      if (this.refreshInFlight === work) this.refreshInFlight = undefined
    }
  }

  private async doRefreshList(full: boolean): Promise<void> {
    const conversations = await this.backend.listConversations()
    const nextListed = new Map<string, HostSession>()
    const changed: HostSession[] = []
    let pinOrder = 0
    let usesOrchestrator = false

    for (const conv of conversations) {
      if (conv.annotations?.archived === true) continue
      // Skip child/subagent sessions unless they have no parent.
      if (conv.metadata?.parentConversationId) continue

      const extra = this.extraOf(conv.id)
      const projectId = conv.metadata?.projectId
      if (projectId && !extra.projectId) extra.projectId = projectId

      if (extra.cwd === undefined) {
        try {
          const meta = await this.backend.getMetadata(conv.id)
          if (meta.cwd) {
            extra.cwd = meta.cwd
            const pid = meta.projectId ?? extra.projectId
            if (pid) {
              extra.projectId = pid
              this.projectCwds.set(pid, meta.cwd)
            }
          }
        } catch {
          // A fresh idle conversation may have no workspace metadata yet.
        }
        if (extra.cwd === undefined && extra.projectId) {
          const knownCwd = this.projectCwds.get(extra.projectId)
          if (knownCwd !== undefined) extra.cwd = knownCwd
        }
      } else if (extra.projectId && !this.projectCwds.has(extra.projectId)) {
        this.projectCwds.set(extra.projectId, extra.cwd)
      }

      if (extra.cwd && !this.announcedCommandCwds.has(extra.cwd)) {
        this.announcedCommandCwds.add(extra.cwd)
        this.send({ type: 'commands', cwd: extra.cwd, commands: defaultCommands() })
      }

      const wasBusy = extra.busySince !== undefined
      const isBusy = isRunning(conv)
      if (isBusy && !wasBusy) {
        extra.busySince = Date.now()
      } else if (!isBusy && wasBusy) {
        extra.busySince = undefined
        await this.backend.clearCancelMarker(conv.id)
      }

      // On initial full load or right after a turn ends, sync transcript-derived context & error.
      if (full || (wasBusy && !isBusy)) {
        await this.syncTranscriptSummary(conv.id, extra)
      }

      const pinned = conv.annotations?.pinned === true ? pinOrder++ : undefined
      const session = this.buildHostSession(conv, extra, pinned)
      nextListed.set(conv.id, session)
      if (session.state?.settings?.model === ORCHESTRATOR.value) usesOrchestrator = true

      const prev = this.listed.get(conv.id)
      if (!full && (prev === undefined || !sessionsEqual(prev, session))) {
        changed.push(session)
        if (prev !== undefined && !statesEqual(prev.state, session.state)) {
          this.send({ type: 'state', session: conv.id, state: session.state ?? {} })
        }
      }
    }

    const removed: string[] = []
    for (const oldId of this.listed.keys()) {
      if (!nextListed.has(oldId)) removed.push(oldId)
    }

    this.listed.clear()
    for (const [id, session] of nextListed.entries()) this.listed.set(id, session)

    if (full) {
      this.send({ type: 'sessions', sessions: [...nextListed.values()], full: true })
    } else if (changed.length > 0 || removed.length > 0) {
      this.send({
        type: 'sessions',
        ...(changed.length > 0 ? { sessions: changed } : {}),
        ...(removed.length > 0 ? { removed } : {}),
      })
    }

    // Desktop can use Orchestrator even when the CLI can't list the account's models.
    const addOrchestrator = usesOrchestrator && !this.models.some(m => m.value === ORCHESTRATOR.value)
    if (addOrchestrator) this.models = [...this.models, ORCHESTRATOR]
    if (full || addOrchestrator) this.send({ type: 'models', models: this.models })

    // A question can already be waiting when the phone opens the session.
    const active = new Set([...nextListed.values()].filter(s => s.state?.busy).map(s => s.id))
    for (const [id, pending] of this.questions) {
      if (!active.has(pending.session)) this.settle(id, pending)
    }
    await Promise.all([...active].map(async session => {
      try {
        const cards = await this.backend.waitingQuestions(session)
        if (this.bridge.connected()) this.syncQuestions(session, cards)
      } catch (error) {
        this.warn('reading questions failed', error)
      }
    }))
  }

  private syncQuestions(session: string, cards: Card[]): void {
    const unseen = new Set(cards)
    for (const [id, pending] of this.questions) {
      if (pending.session !== session) continue
      const current = cards.find(c => sameCard(c, pending.card))
      if (current) unseen.delete(current)
      else this.settle(id, pending)
    }
    for (const card of unseen) {
      const id = `${card.trajectoryId}:${card.stepIndex}:${this.nextQuestion++}`
      this.questions.set(id, { session, card, answered: false })
      this.send({ type: 'decision', ...decision(session, id, card) })
    }
  }

  private settle(id: string, pending: PendingQuestion): void {
    this.questions.delete(id)
    this.send({ type: 'settled', session: pending.session, id })
  }

  private async decide({ session, id, reply }: Extract<DaemonFrame, { type: 'decide' }>): Promise<void> {
    const pending = this.questions.get(id)
    if (!pending || pending.session !== session || pending.answered) return
    pending.answered = true
    if (reply.type === 'pass') return
    try {
      // The desktop may have answered since the last poll. Never apply an old choice to a
      // different question, even when the same tool is called again with the same labels.
      const cards = await this.backend.waitingQuestions(session)
      if (this.questions.get(id) !== pending) return
      if (!cards.some(c => sameCard(c, pending.card))) {
        this.settle(id, pending)
        return
      }
      await this.backend.answerQuestions(session, interaction(pending.card, reply))
    } catch (error) {
      // The daemon consumes each reply once. A still waiting card gets a fresh id next poll.
      if (this.questions.get(id) === pending) this.settle(id, pending)
      this.warn('answering questions failed', error)
    }
  }

  private async syncTranscriptSummary(id: string, extra: SessionExtra): Promise<void> {
    const entries = await this.backend.readTranscript(id)
    if (entries.length === 0) return
    const translator = new Translator(extra.cwd, this.models)
    entries.forEach((entry, idx) => translator.record(idx, entry))
    extra.lastModel = translator.lastModel
    extra.lastError = translator.lastError
    if (translator.lastContextTokens !== undefined) {
      extra.lastTokens = translator.lastContextTokens
      if (this.listed.has(id)) {
        this.emitContext(id, translator.lastContextTokens, extra.overrideModel ?? translator.lastModel)
      }
    }
  }

  private buildHostSession(conv: Conversation, extra: SessionExtra, pinned?: number): HostSession {
    const title = nonEmpty(conv.annotations?.title)
    const lastPrompt = nonEmpty(conv.state?.summary)
    const state = this.stateOf(extra)
    return {
      id: conv.id,
      ...(extra.cwd ? { cwd: extra.cwd } : {}),
      ...(title ? { title } : {}),
      ...(lastPrompt ? { last_prompt: lastPrompt } : {}),
      updated_at_ms: parseTimeMs(conv.state?.updateTime ?? conv.metadata?.createTime),
      ...(pinned !== undefined ? { pinned } : {}),
      ...(extra.lastError ? { last_error: extra.lastError } : {}),
      ...(Object.keys(state).length > 0 ? { state } : {}),
    }
  }

  private stateOf(extra: SessionExtra): SessionState {
    const settings = this.settingsOf(extra)
    return {
      ...(extra.busySince !== undefined ? { busy: true, busy_since_ms: extra.busySince } : {}),
      ...(extra.compactingSince !== undefined ? { compacting_since_ms: extra.compactingSince } : {}),
      ...(settings !== undefined ? { settings } : {}),
    }
  }

  private settingsOf(extra: SessionExtra): Settings | undefined {
    const raw = extra.overrideModel !== undefined ? undefined : extra.lastModel
    const model = extra.overrideModel ?? (raw !== undefined ? splitModelId(raw).model : undefined)
    const effort = extra.overrideModel !== undefined
      ? extra.overrideEffort
      : (raw !== undefined ? splitModelId(raw).effort : undefined)
    if (model === undefined && effort === undefined) return undefined
    return {
      ...(model !== undefined ? { model } : {}),
      ...(effort !== undefined ? { effort } : {}),
    }
  }

  private emitState(sessionId: string): void {
    const extra = this.extraOf(sessionId)
    const state = this.stateOf(extra)
    const existing = this.listed.get(sessionId)
    if (existing !== undefined) {
      const { state: _old, ...rest } = existing
      this.listed.set(sessionId, Object.keys(state).length > 0 ? { ...rest, state } : rest)
    }
    this.send({ type: 'state', session: sessionId, state })
  }

  private emitContext(sessionId: string, tokens: number, modelId?: string): void {
    this.send({
      type: 'context',
      session: sessionId,
      tokens,
      window: windowForModel(modelId),
    })
  }

  // MARK: Daemon requests

  private heard(frame: DaemonFrame): void {
    switch (frame.type) {
      case 'welcome':
        this.log.info(`aeond ${frame.daemon} took Antigravity sessions`)
        break
      case 'request':
        this.answer(frame.id, frame.request)
        break
      case 'unfollow': {
        const follow = this.follows.get(frame.follow)
        if (follow !== undefined) {
          follow.stopWatch()
          this.follows.delete(frame.follow)
        }
        break
      }
      case 'decide':
        void this.decide(frame)
        break
    }
  }

  private answer(id: number, request: HostRequest): void {
    this.handle(request).then(
      value => this.send({ type: 'reply', id, ...(value === undefined ? {} : { value }) }),
      error => this.send({ type: 'reply', id, error: wordsOf(error) }),
    )
  }

  private async handle(request: HostRequest): Promise<unknown> {
    switch (request.type) {
      case 'follow':
        return this.follow(request.follow, request.session, request.from_line, request.tail)
      case 'history':
        return this.history(request.session, request.before_line, request.limit)
      case 'prompt':
        return this.prompt(request.session, request.text)
      case 'create':
        return this.create(request)
      case 'set_model':
        return this.setModel(request.session, request.model, request.effort)
      case 'compact':
        return this.compact(request.session)
      case 'cancel':
        return this.cancel(request.session)
      case 'image':
        return this.image(request.session, request.line, request.index)
      case 'search':
        return this.search(request.query, request.session, request.limit)
      case 'set_mode':
        throw new Error(`${NAME} doesn't change permission modes from Aeon`)
      case 'queue':
        throw new Error(`${NAME} doesn't edit or unsend queued messages`)
    }
    throw new Error(`${NAME} doesn't know this request: update its Aeon plugin`)
  }

  private async follow(
    followId: number,
    sessionId: string,
    fromLine: number | undefined,
    tail: number | undefined,
  ): Promise<{ first_line: number; next_line: number }> {
    const existing = this.follows.get(followId)
    if (existing !== undefined) {
      existing.stopWatch()
      this.follows.delete(followId)
    }

    const extra = this.extraOf(sessionId)
    const entries = await this.backend.readTranscript(sessionId)
    const translator = new Translator(extra.cwd, this.models)
    const allRecords = entries.map((entry, idx) => translator.record(idx, entry))

    if (translator.lastModel !== undefined) extra.lastModel = translator.lastModel
    if (translator.lastContextTokens !== undefined) {
      extra.lastTokens = translator.lastContextTokens
      this.emitContext(sessionId, translator.lastContextTokens, extra.overrideModel ?? translator.lastModel)
    }

    const total = allRecords.length
    const start =
      fromLine !== undefined
        ? Math.min(Math.max(0, fromLine), total)
        : tail !== undefined
          ? Math.max(0, total - Math.max(0, tail))
          : 0

    const slice = allRecords.slice(start)
    for (let i = 0; i < slice.length; i += BATCH) {
      this.send({ type: 'records', follow: followId, records: slice.slice(i, i + BATCH) })
    }

    const state: FollowState = {
      session: sessionId,
      translator,
      sent: total,
      stopWatch: () => {},
      flushing: false,
      pendingFlush: false,
    }
    state.stopWatch = this.backend.watchTranscript(sessionId, () => {
      void this.flushFollow(followId, state)
    })
    this.follows.set(followId, state)
    return { first_line: start, next_line: total }
  }

  private async flushFollow(followId: number, state: FollowState): Promise<void> {
    if (state.flushing) {
      state.pendingFlush = true
      return
    }
    state.flushing = true
    try {
      do {
        state.pendingFlush = false
        if (this.follows.get(followId) !== state) return
        const entries = await this.backend.readTranscript(state.session)
        if (this.follows.get(followId) !== state) return
        if (entries.length <= state.sent) continue

        const records: Record[] = []
        const prevTokens = state.translator.lastContextTokens
        for (let i = state.sent; i < entries.length; i++) {
          records.push(state.translator.record(i, entries[i]!))
        }
        state.sent = entries.length
        for (let i = 0; i < records.length; i += BATCH) {
          this.send({ type: 'records', follow: followId, records: records.slice(i, i + BATCH) })
        }
        const extra = this.extraOf(state.session)
        if (state.translator.lastModel !== undefined) extra.lastModel = state.translator.lastModel
        if (state.translator.lastContextTokens !== undefined && state.translator.lastContextTokens !== prevTokens) {
          extra.lastTokens = state.translator.lastContextTokens
          this.emitContext(state.session, state.translator.lastContextTokens, extra.overrideModel ?? extra.lastModel)
        }
      } while (state.pendingFlush)
    } catch (e) {
      this.warn(`follow ${followId} read failed`, e)
    } finally {
      state.flushing = false
    }
  }

  private async history(
    sessionId: string,
    beforeLine: number,
    limit: number,
  ): Promise<{ records: Record[]; from_line: number }> {
    if (beforeLine <= 0 || limit <= 0) return { records: [], from_line: 0 }
    const extra = this.extraOf(sessionId)
    const entries = await this.backend.readTranscript(sessionId)
    const end = Math.min(beforeLine, entries.length)
    const translator = new Translator(extra.cwd)
    const allRecords: Record[] = []
    for (let i = 0; i < end; i++) {
      allRecords.push(translator.record(i, entries[i]!))
    }
    const from = Math.max(0, end - limit)
    return { records: allRecords.slice(from, end), from_line: from }
  }

  private async prompt(sessionId: string, text: string): Promise<undefined> {
    const extra = this.extraOf(sessionId)
    const modelId =
      extra.overrideModel !== undefined
        ? resolveModelId(this.models, extra.overrideModel, extra.overrideEffort)
        : undefined
    await this.backend.clearCancelMarker(sessionId)
    await this.backend.sendMessage(sessionId, text, modelId)
    extra.busySince ??= Date.now()
    extra.lastError = undefined
    this.emitState(sessionId)
    void this.refreshList(false).catch(e => this.warn('refresh after prompt failed', e))
    return undefined
  }

  private async create(request: Extract<HostRequest, { type: 'create' }>): Promise<{ session: string }> {
    const projectId = await this.backend.projectFor(request.cwd, this.projectCwds)
    const modelId = resolveModelId(this.models, request.model, request.effort)
    const conv = await this.backend.createConversation({
      projectId,
      ...(modelId === undefined ? {} : { model: modelId }),
      prompt: request.text,
    })
    const extra = this.extraOf(conv.id)
    extra.cwd = resolve(request.cwd)
    extra.projectId = projectId
    extra.busySince = Date.now()
    if (request.model !== undefined) {
      extra.overrideModel = request.model
      extra.overrideEffort = request.effort
    }
    const session = this.buildHostSession(conv, extra)
    this.listed.set(conv.id, session)
    this.send({ type: 'sessions', sessions: [session] })
    void this.refreshList(false).catch(e => this.warn('refresh after create failed', e))
    return { session: conv.id }
  }

  private setModel(sessionId: string, model?: string, effort?: string): undefined {
    const extra = this.extraOf(sessionId)
    if (model !== undefined) {
      const resolved = resolveModelId(this.models, model, effort)
      if (resolved === undefined && model !== 'default') {
        throw new Error(`${NAME} doesn't offer ${model} now`)
      }
      extra.overrideModel = model === 'default' ? undefined : model
      extra.overrideEffort = model === 'default' ? undefined : effort
    } else if (effort !== undefined) {
      const current = extra.overrideModel ?? (extra.lastModel ? splitModelId(extra.lastModel).model : undefined)
      if (current === undefined) throw new Error('Pick a model before choosing an effort level')
      extra.overrideModel = current
      extra.overrideEffort = effort
    } else {
      extra.overrideModel = undefined
      extra.overrideEffort = undefined
    }
    this.emitState(sessionId)
    return undefined
  }

  private async compact(sessionId: string): Promise<undefined> {
    const extra = this.extraOf(sessionId)
    extra.compactingSince = Date.now()
    this.emitState(sessionId)
    try {
      await this.backend.sendMessage(sessionId, '/compact')
      const deadline = Date.now() + COMPACT_WAIT_MS
      while (Date.now() < deadline) {
        const conv = await this.backend.getConversation(sessionId)
        if (!isRunning(conv)) break
        await sleep(COMPACT_POLL_MS)
      }
    } finally {
      extra.compactingSince = undefined
      extra.busySince = undefined
      await this.syncTranscriptSummary(sessionId, extra).catch(() => {})
      this.emitState(sessionId)
    }
    return undefined
  }

  private async cancel(sessionId: string): Promise<undefined> {
    const extra = this.extraOf(sessionId)
    if (extra.busySince === undefined) {
      try {
        const conv = await this.backend.getConversation(sessionId)
        if (!isRunning(conv)) return undefined
      } catch {
        return undefined
      }
    }
    await this.backend.writeCancelMarker(sessionId)
    return undefined
  }

  private async image(sessionId: string, line: number, index: number): Promise<{ media_type: string; data: string }> {
    const entries = await this.backend.readTranscript(sessionId)
    const entry = entries[line]
    if (entry === undefined) throw new Error('No such picture')
    const ref = imagesOf(entry)[index]
    if (ref === undefined) throw new Error('No such picture')
    const cwd = this.extraOf(sessionId).cwd
    return this.backend.readImage(ref.uri, cwd ? [cwd] : [])
  }

  private async search(query: string, sessionId?: string, limit = 30): Promise<{ messages: MessageHit[] }> {
    const needle = query.trim().toLowerCase()
    if (needle === '') return { messages: [] }
    const ids = sessionId !== undefined ? [sessionId] : [...this.listed.keys()]
    const hits: MessageHit[] = []

    for (const id of ids) {
      if (hits.length >= limit) break
      const entries = await this.backend.readTranscript(id)
      for (let line = entries.length - 1; line >= 0; line--) {
        if (hits.length >= limit) break
        const entry = entries[line]!
        let role: string | undefined
        let text = ''
        if (entry.type === 'USER_INPUT' && (entry.source === undefined || entry.source === 'USER_EXPLICIT')) {
          role = 'user'
          text = typeof entry.content === 'string' ? cleanUserInput(entry.content) : ''
        } else if (entry.type === 'PLANNER_RESPONSE') {
          role = 'assistant'
          text = typeof entry.content === 'string' ? entry.content : ''
        }
        if (role === undefined || text === '') continue
        const found = matchSnippet(text, needle)
        if (found !== undefined) {
          hits.push({ session_id: id, line, role, snippet: found.snippet, ranges: found.ranges })
        }
      }
    }
    return { messages: hits }
  }

  // MARK: Helpers

  private extraOf(id: string): SessionExtra {
    let extra = this.extras.get(id)
    if (extra === undefined) {
      extra = {}
      this.extras.set(id, extra)
    }
    return extra
  }

  private send(frame: HostFrame): void {
    this.bridge.send(frame)
  }

  private warn(message: string, error: unknown): void {
    this.log.warn(`aeon: ${message}: ${wordsOf(error)}`)
  }
}

function sameCard(a: Card, b: Card): boolean {
  return a.trajectoryId === b.trajectoryId && a.stepIndex === b.stepIndex && a.call === b.call &&
    JSON.stringify(a.questions) === JSON.stringify(b.questions)
}

function isRunning(conv: Conversation): boolean {
  const s = conv.state?.runState
  return s === 'RUN_STATE_RUNNING' || s === 'RUN_STATE_CANCELLING'
}

function nonEmpty(value: string | undefined): string | undefined {
  return typeof value === 'string' && value.trim() !== '' ? value : undefined
}

function parseTimeMs(iso: string | undefined): number {
  if (!iso) return Date.now()
  const ms = Date.parse(iso)
  return Number.isNaN(ms) ? Date.now() : ms
}

function sessionsEqual(a: HostSession, b: HostSession): boolean {
  return JSON.stringify(a) === JSON.stringify(b)
}

function statesEqual(a: SessionState | undefined, b: SessionState | undefined): boolean {
  return JSON.stringify(a ?? {}) === JSON.stringify(b ?? {})
}

function matchSnippet(text: string, needle: string): { snippet: string; ranges: [number, number][] } | undefined {
  const lower = text.toLowerCase()
  const idx = lower.indexOf(needle)
  if (idx < 0) return undefined
  const start = Math.max(0, idx - 40)
  const end = Math.min(text.length, idx + needle.length + 60)
  const prefix = start > 0 ? '…' : ''
  const suffix = end < text.length ? '…' : ''
  const rawSlice = text.slice(start, end).replace(/\s+/g, ' ')
  const snippet = `${prefix}${rawSlice}${suffix}`
  const matchAt = snippet.toLowerCase().indexOf(needle)
  if (matchAt < 0) return { snippet, ranges: [] }
  return { snippet, ranges: [[matchAt, matchAt + needle.length]] }
}

function sleep(ms: number): Promise<void> {
  return new Promise(resolvePromise => setTimeout(resolvePromise, ms))
}

export function wordsOf(error: unknown): string {
  if (error instanceof Error && error.message !== '') return error.message
  return `${NAME} couldn't do it`
}
