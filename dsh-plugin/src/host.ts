// DeepSeek Harness's sessions served to aeond: the plugin's side of the agent host protocol. The
// daemon reads no format of DSH's: this file puts DSH's sessions, events and services in the
// protocol's terms and the daemon's requests in DSH's.

import type { BridgeEvents, Link } from './bridge.ts'
import { NAME, agentInfo, commandsOf, modelValue, modelsOf, selectionOf } from './catalog.ts'
import { Decisions, type DecisionHost } from './decisions.ts'
import type {
  Agent,
  Agents,
  Context,
  FollowFrame,
  HistoryRecord,
  Logger,
  Projections,
  SessionAddress,
  SessionEvent,
  SessionSummary,
  TokenMeter,
  WorkspaceRegistry,
} from './dsh.ts'
import type { DaemonFrame, HostFrame, HostRequest, HostSession, Record, SessionState, Settings } from './protocol.ts'
import { PROTOCOL } from './protocol.ts'
import { SAID, Translator, contextTokens, errorKind, imagesOf } from './timeline.ts'
import { parseArgs } from './tools.ts'

type Args = { [key: string]: unknown }

/** How long a request may take before the daemon stops waiting: DSH's own calls are cut sooner. */
const REQUEST_WAIT = 25_000
/** Records per frame of a follow's backlog. */
const BATCH = 200
/**
 * DSH pages its history by messages, and the daemon asks for lines: a message takes about four
 * events of the log (its step, its calls and their results).
 */
const EVENTS_PER_MESSAGE = 4
/** How often the sidebar's pins and archive are looked at: DSH tells no change of them. */
const SIDEBAR_EVERY = 5_000

/** What the hello says of the host besides its agent. */
export interface About {
  /** DSH's version. */
  version: string
  /** The plugin's. */
  plugin: string
  /** How the daemon starts DSH when it isn't running. */
  launch?: { type: 'mac_app'; bundle_id: string }
}

/** What the plugin knows of a session beyond DSH's list, from its events as they come. */
interface Live {
  busySince?: number
  compactingSince?: number
  lastError?: string
  /** The calls of the turn under way, for its decisions, and whether each has its result. */
  calls: Map<string, { name: string; args: Args; done?: boolean }>
}

export class Host implements DecisionHost {
  readonly decisions = new Decisions(this)
  private readonly bridge: Link
  /** The sessions as the daemon was last told them. */
  private readonly listed = new Map<string, HostSession>()
  /** Each subagent's session's parent. */
  private readonly parents = new Map<string, string>()
  private readonly live = new Map<string, Live>()
  private readonly follows = new Map<number, AbortController>()
  private sidebar = ''
  private watching?: ReturnType<typeof setInterval>
  private refreshing?: ReturnType<typeof setTimeout>

  private readonly ctx: Context
  private readonly log: Logger
  private readonly about: About

  /** `connect` opens the link to the daemon that tells the host `events`. */
  constructor(ctx: Context, log: Logger, about: About, connect: (events: BridgeEvents) => Link) {
    this.ctx = ctx
    this.log = log
    this.about = about
    this.bridge = connect({
      connected: () => this.hello(),
      heard: frame => this.heard(frame),
      lost: () => this.endFollows(),
    })
  }

  start(): void {
    this.bridge.start()
    this.watching = setInterval(() => this.lookAtSidebar(), SIDEBAR_EVERY)
  }

  stop(): void {
    clearInterval(this.watching)
    clearTimeout(this.refreshing)
    this.endFollows()
    this.bridge.stop()
  }

  private endFollows(): void {
    for (const follow of this.follows.values()) follow.abort()
    this.follows.clear()
  }

  /** Says everything anew to the daemon, as a new connection: DSH's modes are in the hello. */
  reconnect(): void {
    this.bridge.reconnect()
  }

  // MARK: DecisionHost

  connected(): boolean {
    return this.bridge.connected()
  }

  send(frame: HostFrame): void {
    this.bridge.send(frame)
  }

  root(session: string): string {
    let id = session
    for (let parent = this.parents.get(id); parent !== undefined; parent = this.parents.get(id)) id = parent
    return id
  }

  call(session: string, id: string): { name: string; args: Args } | undefined {
    return this.live.get(session)?.calls.get(id)
  }

  pendingCall(session: string, name: string): string | undefined {
    const calls = [...(this.live.get(session)?.calls.entries() ?? [])]
    return calls.reverse().find(([, call]) => call.name === name && !call.done)?.[0]
  }

  redispatch<T>(carrier: object, name: string, request: object, last: () => Promise<T>): Promise<T> {
    return this.ctx.waterfall(carrier, name, request, last)
  }

  warn(message: string, error: unknown): void {
    this.log.warn('%s: %s', message, error instanceof Error ? error.message : String(error))
  }

  // MARK: What DSH tells

  /** An event of a session's log, as it is written. */
  event(sessionId: string, event: SessionEvent): void {
    const live = this.liveOf(sessionId)
    const data = event.data ?? {}
    switch (event.type) {
      case 'turn/start':
        live.calls.clear()
        // A new session is blank, and not listed, until its first turn starts; DSH says nothing
        // more of it in its list's events.
        if (!this.listed.has(sessionId) && !this.parents.has(sessionId)) this.relist()
        break
      case 'assistant/message':
        for (const block of data.message?.content ?? []) {
          if (block.type === 'tool-call') live.calls.set(block.id, { name: block.name, args: parseArgs(block.arguments) })
        }
        if (data.usage !== undefined) this.context(sessionId, contextTokens(data.usage))
        break
      case 'tool/call':
        if (!live.calls.has(data.callId)) live.calls.set(data.callId, { name: data.name, args: parseArgs(data.arguments) })
        break
      case 'tool/ptc-dispatch-start':
        live.calls.set(data.subCallId, { name: data.name, args: parseArgs(data.arguments) })
        break
      case 'tool/result':
        this.settle(live, data.message?.toolCallId)
        break
      case 'tool/ptc-dispatch':
        this.settle(live, data.subCallId)
        break
      case 'turn/end':
        live.calls.clear()
        if (data.reason?.kind === 'error') {
          live.lastError = errorKind(data.reason.error?.code)
          this.changed(sessionId)
        }
        break
      case 'user/message':
        if (live.lastError !== undefined && SAID.has(data.source?.kind)) {
          live.lastError = undefined
          this.changed(sessionId)
        }
        break
      case 'compaction/start':
        live.compactingSince = event.time
        this.state(sessionId)
        break
      case 'compaction/end':
        live.compactingSince = undefined
        this.state(sessionId)
        this.context(sessionId)
        break
      case 'session/title':
        if (typeof data.title === 'string') this.changed(sessionId, { title: data.title })
        break
      case 'permission/preset':
      case 'model/selection':
        this.state(sessionId)
        break
    }
  }

  /** A session came into the list, or changed in it. */
  added(summary: SessionSummary): void {
    if (summary.parentSessionId !== undefined) this.parents.set(summary.sessionId, summary.parentSessionId)
    const session = this.visible(summary, this.registry())
    if (session === undefined) return
    this.listed.set(session.id, session)
    this.send({ type: 'sessions', sessions: [session] })
  }

  removed(sessionId: string): void {
    this.live.delete(sessionId)
    if (this.listed.delete(sessionId)) this.send({ type: 'sessions', removed: [sessionId] })
  }

  status(sessionId: string, running: boolean): void {
    const live = this.liveOf(sessionId)
    if (running && live.busySince === undefined) live.busySince = Date.now()
    if (!running) live.busySince = undefined
    this.state(sessionId)
  }

  activity(sessionId: string, updatedAt: number): void {
    this.changed(sessionId, { updated_at_ms: updatedAt })
  }

  /** A session's agent came up: the commands it takes, in its folder. */
  agentCreated(agent: Agent): void {
    this.commands(agent)
    this.state(agent.session.id)
  }

  commandsChanged(): void {
    for (const agent of this.agents()?.list() ?? []) this.commands(agent)
  }

  modelsChanged(): void {
    this.quietly('models', this.models())
  }

  // MARK: Telling the daemon

  private async hello(): Promise<void> {
    this.send({
      type: 'hello',
      agent: agentInfo(this.ctx.permissionPresets),
      version: this.about.version,
      plugin: this.about.plugin,
      protocol: PROTOCOL,
      ...(this.about.launch === undefined ? {} : { launch: this.about.launch }),
    })
    await this.list()
    for (const frame of this.decisions.frames()) this.send(frame)
    await this.models()
    this.commandsChanged()
    for (const agent of this.agents()?.list() ?? []) this.context(agent.session.id)
  }

  /** Sends the whole list. */
  private async list(): Promise<void> {
    const { items } = await this.ctx.sessionController.list({}, AbortSignal.timeout(REQUEST_WAIT))
    const registry = this.registry()
    this.sidebar = fingerprint(registry)
    this.listed.clear()
    for (const summary of items) {
      if (summary.parentSessionId !== undefined) this.parents.set(summary.sessionId, summary.parentSessionId)
      const session = this.visible(summary, registry)
      if (session !== undefined) this.listed.set(session.id, session)
    }
    this.send({ type: 'sessions', sessions: [...this.listed.values()], full: true })
  }

  /**
   * The session as the apps list it, or none for one DSH's sidebar doesn't show: a subagent's,
   * one with nothing in it yet, an archived one.
   */
  private visible(summary: SessionSummary, registry: WorkspaceRegistry | undefined): HostSession | undefined {
    if (summary.origin === 'subagent' || summary.blank) return undefined
    if (registry?.archivedSessionIds.includes(summary.sessionId)) return undefined
    const id = summary.sessionId
    const live = this.live.get(id)
    const title = summary.projections?.values?.title
    const pinned = registry?.pinnedSessionIds.indexOf(id) ?? -1
    if (summary.running) {
      const l = this.liveOf(id)
      l.busySince ??= Date.now()
    }
    const state = this.stateOf(id, summary.running)
    return {
      id,
      ...(summary.cwd ? { cwd: summary.cwd } : {}),
      ...(typeof title === 'string' && title !== '' ? { title } : {}),
      updated_at_ms: summary.updatedAt,
      ...(pinned >= 0 ? { pinned } : {}),
      ...(live?.lastError === undefined ? {} : { last_error: live.lastError }),
      ...(Object.keys(state).length > 0 ? { state } : {}),
    }
  }

  /** Tells the daemon a listed session changed. */
  private changed(sessionId: string, change: Partial<HostSession> = {}): void {
    const session = this.listed.get(sessionId)
    if (session === undefined) return
    const lastError = this.live.get(sessionId)?.lastError
    const { last_error: _, ...rest } = session
    const next: HostSession = { ...rest, ...change, ...(lastError === undefined ? {} : { last_error: lastError }) }
    this.listed.set(sessionId, next)
    this.send({ type: 'sessions', sessions: [next] })
  }

  private state(sessionId: string): void {
    const session = this.listed.get(sessionId)
    if (session === undefined) return
    const state = this.stateOf(sessionId, this.live.get(sessionId)?.busySince !== undefined)
    const { state: _, ...rest } = session
    this.listed.set(sessionId, Object.keys(state).length > 0 ? { ...rest, state } : rest)
    this.send({ type: 'state', session: sessionId, state })
  }

  private stateOf(sessionId: string, busy: boolean): SessionState {
    const live = this.live.get(sessionId)
    const settings = this.settings(sessionId)
    return {
      ...(busy ? { busy: true } : {}),
      ...(busy && live?.busySince !== undefined ? { busy_since_ms: live.busySince } : {}),
      ...(live?.compactingSince === undefined ? {} : { compacting_since_ms: live.compactingSince }),
      ...(settings === undefined ? {} : { settings }),
    }
  }

  /** The session's preset and model, while its agent is up: a cold session isn't read for them. */
  private settings(sessionId: string): Settings | undefined {
    const agent = this.agents()?.get(sessionId)
    if (agent === undefined) return undefined
    try {
      const selection = agent.model.current()
      return {
        mode: this.ctx.permissionPresets.current(agent.session),
        ...(selection === undefined ? {} : { model: modelValue(selection) }),
        ...(selection?.reasoningEffort === undefined ? {} : { effort: selection.reasoningEffort }),
        sets_mode: true,
      }
    } catch (e) {
      this.warn('session settings not read', e)
      return undefined
    }
  }

  /** How full the session's context is, as DSH's meter has it. */
  private context(sessionId: string, tokens?: number): void {
    const agent = this.agents()?.get(sessionId)
    const meter = this.service<TokenMeter>('tokenMeter')
    if (agent === undefined || meter === undefined || !this.listed.has(sessionId)) return
    try {
      const pressure = meter.contextPressure(agent.session)
      if (pressure.contextWindow === undefined) return
      const used = tokens ?? pressure.pressureTokens
      const breakdown = this.service<Projections>('sessionProjections')?.snapshot(agent.session, ['contextBreakdown'])
        .values.contextBreakdown
      this.send({
        type: 'context',
        session: sessionId,
        ...(used === undefined ? {} : { tokens: used }),
        window: pressure.contextWindow,
        ...(breakdown
          ? { parts: { system: breakdown.systemTokens ?? 0, tools: breakdown.toolsTokens ?? 0, messages: breakdown.messageTokens ?? 0 } }
          : {}),
      })
    } catch (e) {
      this.warn('context not measured', e)
    }
  }

  private async models(): Promise<void> {
    const catalog = await this.ctx.sessionController.modelCatalog()
    this.send({ type: 'models', models: modelsOf(catalog) })
  }

  private commands(agent: Agent): void {
    const cwd = this.listed.get(agent.session.id)?.cwd ?? agent.session.header?.cwd
    if (cwd === undefined) return
    try {
      this.send({ type: 'commands', cwd, commands: commandsOf(this.ctx.commands.list(agent)) })
    } catch (e) {
      this.warn('commands not listed', e)
    }
  }

  /** Sends the list again when a session was pinned, unpinned, archived or restored. */
  private lookAtSidebar(): void {
    if (!this.connected()) return
    const now = fingerprint(this.registry())
    if (now === this.sidebar) return
    this.sidebar = now
    this.relist()
  }

  /** Sends the whole list soon, once for what asks for it meanwhile. */
  private relist(): void {
    if (!this.connected()) return
    clearTimeout(this.refreshing)
    this.refreshing = setTimeout(() => this.quietly('list', this.list()), 0)
  }

  // MARK: What the daemon asks

  private heard(frame: DaemonFrame): void {
    switch (frame.type) {
      case 'welcome':
        this.log.info('aeond %s took the sessions', frame.daemon)
        break
      case 'request':
        this.answer(frame.id, frame.request)
        break
      case 'decide':
        this.decisions.decide(frame.id, frame.reply)
        break
      case 'unfollow':
        this.follows.get(frame.follow)?.abort()
        this.follows.delete(frame.follow)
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
    const sessions = this.ctx.sessionController
    switch (request.type) {
      case 'follow':
        return this.follow(request.follow, request.session, request.from_line, request.tail)
      case 'history':
        return this.history(request.session, request.before_line, request.limit)
      case 'prompt':
        return this.prompt(request.session, request.message, request.text, request.now === true)
      case 'queue': {
        const state = await sessions.state({ sessionId: request.session }, AbortSignal.timeout(REQUEST_WAIT))
        const item = state.queue?.find(i => i.rpcId === request.message)
        if (item === undefined) throw new Error(`${NAME} has this message already`)
        const action =
          request.action.type === 'edit'
            ? { kind: 'edit' as const, content: [{ type: 'text' as const, text: request.action.text }] }
            : { kind: request.action.type }
        await sessions.updateQueue({ sessionId: request.session, itemId: item.id, action })
        return undefined
      }
      case 'cancel':
        await sessions.cancel({ sessionId: request.session })
        return undefined
      case 'compact':
        await this.command(request.session, '/compact')
        return undefined
      case 'set_mode':
        await this.setMode(await this.agent(request.session), request.mode)
        this.state(request.session)
        return undefined
      case 'set_model': {
        const agent = await this.agent(request.session)
        const catalog = await sessions.modelCatalog()
        agent.model.select(selectionOf(catalog, agent.model.current(), request.model, request.effort))
        this.state(request.session)
        return undefined
      }
      case 'create':
        return this.create(request)
      case 'image':
        return this.image(request.session, request.line, request.index)
      case 'search': {
        const { items } = await sessions.search({ query: request.query }, AbortSignal.timeout(REQUEST_WAIT))
        // DSH says which sessions have the words, not where in them.
        const found = [...new Set(items.map(i => this.root(i.sessionId)))].filter(
          id => this.listed.has(id) && (request.session === undefined || id === request.session),
        )
        return { sessions: found.slice(0, request.limit ?? found.length) }
      }
    }
    throw new Error(`${NAME} doesn't know this request: update its Aeon plugin`)
  }

  /**
   * Sends the session's records from `fromLine` (or DSH's window of its latest messages, about
   * `tail` lines), replies, then sends each new one until the daemon unfollows.
   */
  private async follow(
    follow: number,
    sessionId: string,
    fromLine: number | undefined,
    tail: number | undefined,
  ): Promise<{ first_line: number; next_line: number }> {
    const abort = new AbortController()
    this.follows.get(follow)?.abort()
    this.follows.set(follow, abort)
    const address = addressOf(sessionId)
    const translator = new Translator(this.listed.get(sessionId)?.cwd)
    const frames = this.ctx.sessionController
      .follow({ address, ...(tail === undefined ? {} : { maxMessages: messagesFor(tail) }) }, abort.signal)
      [Symbol.asyncIterator]()
    const first = await frames.next()
    if (first.done || first.value.type !== 'snapshot') throw new Error(`${NAME} didn't open the session`)
    const { cursor } = first.value
    let events = first.value.records.map(r => r.event)
    let firstLine = events[0]?.seq ?? cursor + 1
    if (fromLine !== undefined) {
      const from = Math.min(fromLine, cursor + 1)
      // Read back to `from`: the page that reaches it starts at a message, a little before it,
      // which tells the translator of the calls whose results come after `from`.
      while (firstLine > from) {
        const page = await this.ctx.sessionController.events(
          { address, beforeSeq: firstLine, throughSeq: cursor },
          abort.signal,
        )
        const older = page.records.map(r => r.event)
        if (older.length === 0) break
        events = [...older, ...events]
        firstLine = older[0]!.seq
        if (!page.hasMore) break
      }
      firstLine = from
    }
    const records = events.map(event => translator.record(event)).filter(r => r.line >= firstLine)
    for (let i = 0; i < records.length; i += BATCH) {
      this.send({ type: 'records', follow, records: records.slice(i, i + BATCH) })
    }
    this.quietly('follow', this.tailOf(follow, frames, translator, cursor, abort.signal))
    return { first_line: firstLine, next_line: cursor + 1 }
  }

  private async tailOf(
    follow: number,
    frames: AsyncIterator<FollowFrame>,
    translator: Translator,
    cursor: number,
    signal: AbortSignal,
  ): Promise<void> {
    let error: string | undefined
    try {
      let last = cursor
      for (let next = await frames.next(); !next.done; next = await frames.next()) {
        const frame = next.value
        if (frame.type !== 'event' || frame.event.seq <= last) continue
        last = frame.event.seq
        this.send({ type: 'records', follow, records: [translator.record(frame.event)] })
      }
    } catch (e) {
      if (!signal.aborted) error = wordsOf(e)
    }
    if (signal.aborted) return
    this.follows.delete(follow)
    this.send({ type: 'follow_ended', follow, ...(error === undefined ? {} : { error }) })
  }

  private async history(sessionId: string, beforeLine: number, limit: number): Promise<{ records: Record[]; from_line: number }> {
    if (beforeLine <= 0) return { records: [], from_line: 0 }
    const page = await this.ctx.sessionController.events(
      { address: addressOf(sessionId), beforeSeq: beforeLine, maxMessages: messagesFor(limit) },
      AbortSignal.timeout(REQUEST_WAIT),
    )
    const translator = new Translator(this.listed.get(sessionId)?.cwd)
    const records = page.records.map((r: HistoryRecord) => translator.record(r.event)).filter(r => r.line < beforeLine)
    return { records, from_line: page.hasMore ? (records[0]?.line ?? beforeLine) : 0 }
  }

  /** A person's message: a slash command DSH has runs as one, anything else is a prompt. */
  private async prompt(sessionId: string, message: string, text: string, now: boolean): Promise<undefined> {
    const command = /^\/(\S+)/.exec(text.trim())?.[1]
    if (command !== undefined) {
      const agent = await this.agent(sessionId)
      if (this.ctx.commands.find(agent, command) !== undefined) {
        await this.run(agent, text.trim())
        return undefined
      }
    }
    await this.ctx.sessionController.prompt(
      { requestId: message, sessionId, mode: now ? 'steer' : 'queue', content: [{ type: 'text', text }] },
      AbortSignal.timeout(REQUEST_WAIT),
    )
    return undefined
  }

  private async create(request: Extract<HostRequest, { type: 'create' }>): Promise<{ session: string }> {
    const { sessionId } = await this.ctx.sessionController.create({ cwd: request.cwd })
    if (request.mode !== undefined) await this.setMode(await this.agent(sessionId), request.mode)
    if (request.model !== undefined || request.effort !== undefined) {
      const agent = await this.agent(sessionId)
      const catalog = await this.ctx.sessionController.modelCatalog()
      agent.model.select(selectionOf(catalog, agent.model.current(), request.model, request.effort))
    }
    await this.prompt(sessionId, request.message, request.text, false)
    return { session: sessionId }
  }

  private async image(sessionId: string, line: number, index: number): Promise<{ media_type: string; data: string }> {
    const page = await this.ctx.sessionController.events(
      { address: addressOf(sessionId), throughSeq: line, maxMessages: 1 },
      AbortSignal.timeout(REQUEST_WAIT),
    )
    const event = page.records.find(r => r.event.seq === line)?.event
    const ref = event === undefined ? undefined : imagesOf(event)[index]
    if (ref === undefined) throw new Error('No such picture')
    const { attachment, data } = await this.ctx.sessionController.attachment({ sessionId, attachment: ref })
    return { media_type: attachment.mediaType, data }
  }

  /**
   * Switches the session's preset as DSH's window does, with its `/permission` command, which the
   * session's log keeps: not to the one it is in.
   */
  private async setMode(agent: Agent, mode: string): Promise<void> {
    if (mode === this.ctx.permissionPresets.current(agent.session)) return
    await this.run(agent, `/permission ${mode}`)
  }

  /** Runs one of DSH's slash commands in the session: its error, as DSH words it, fails. */
  private async command(sessionId: string, line: string): Promise<void> {
    await this.run(await this.agent(sessionId), line)
  }

  private async run(agent: Agent, line: string): Promise<void> {
    const done = await this.ctx.commands.execute(agent, line, [], AbortSignal.timeout(15 * 60_000))
    if (done === undefined) throw new Error(`${NAME} has no command ${line.split(' ')[0]}`)
    if (done.result.kind === 'error') throw new Error(done.result.text ?? `${line.split(' ')[0]} failed`)
  }

  /** The session's agent, brought up if it is cold. */
  private async agent(sessionId: string): Promise<Agent> {
    const resolved = await this.ctx.sessionController.resolveAgent(sessionId)
    if ('error' in resolved) throw new Error(resolved.error.message ?? `${NAME} can't open the session`)
    return resolved.agent
  }

  // MARK: Helpers

  private liveOf(sessionId: string): Live {
    let live = this.live.get(sessionId)
    if (live === undefined) {
      live = { calls: new Map() }
      this.live.set(sessionId, live)
    }
    return live
  }

  private settle(live: Live, callId: unknown): void {
    const call = typeof callId === 'string' ? live.calls.get(callId) : undefined
    if (call !== undefined) call.done = true
  }

  private agents(): Agents | undefined {
    return this.service<Agents>('agents')
  }

  private registry(): WorkspaceRegistry | undefined {
    const registry = this.service<WorkspaceRegistry>('workspaceRegistry')
    try {
      // The registry throws until it has started.
      return registry === undefined ? undefined : { archivedSessionIds: registry.archivedSessionIds, pinnedSessionIds: registry.pinnedSessionIds }
    } catch {
      return undefined
    }
  }

  private service<T>(name: string): T | undefined {
    try {
      return (this.ctx.get(name) as T | undefined) ?? undefined
    } catch {
      return undefined
    }
  }

  /** Runs `work` in the background: a failure is logged, never thrown into DSH's host. */
  private quietly(what: string, work: Promise<unknown>): void {
    work.catch(e => this.warn(`aeon: ${what}`, e))
  }
}

function addressOf(sessionId: string): SessionAddress {
  return { kind: 'session', sessionId }
}

function messagesFor(lines: number): number {
  return Math.max(1, Math.ceil(lines / EVENTS_PER_MESSAGE))
}

function fingerprint(registry: WorkspaceRegistry | undefined): string {
  return registry === undefined ? '' : `${registry.pinnedSessionIds.join(',')}|${registry.archivedSessionIds.join(',')}`
}

/** An error in the person's words: DSH's message, without its code. */
export function wordsOf(error: unknown): string {
  if (error instanceof Error && error.message !== '') return error.message
  return `${NAME} couldn't do it`
}
