// A DeepSeek Harness host as far as the plugin reads it, and a daemon link that keeps what the
// plugin says: enough to run `Host` without DSH or aeond.

import type { BridgeEvents, Link } from '../src/bridge.ts'
import type { Agent, Context, FollowFrame, ModelCatalog, SessionEvent, SessionSummary } from '../src/dsh.ts'
import { Host } from '../src/host.ts'
import type { DaemonFrame, HostFrame } from '../src/protocol.ts'

export const CATALOG: ModelCatalog = {
  default: { provider: 'deepseek-official', model: 'deepseek-flash' },
  groups: [
    {
      id: 'deepseek-official',
      name: 'DeepSeek API',
      models: [
        {
          id: 'deepseek-v4-pro',
          name: 'DeepSeek-V4-Pro',
          reasoning: { efforts: [{ id: 'off', name: 'Off' }, { id: 'high', name: 'High' }, { id: 'max', name: 'Max' }], defaultEffort: 'high' },
        },
        { id: 'deepseek-flash', name: 'DeepSeek-V4.1-Flash', description: 'Fast' },
      ],
    },
    { id: 'local', name: 'Local', models: [{ id: 'qwen', name: 'Qwen' }] },
  ],
}

export const PRESETS = [
  { value: 'read-only', name: 'read-only', description: 'Asks before any write' },
  { value: 'workspace-write', name: 'workspace-write' },
  { value: 'danger-full-access', name: 'danger-full-access' },
  { value: 'auto', name: 'auto' },
]

/** The link the host speaks through: frames it sent, and the daemon's to give it. */
export class FakeLink implements Link {
  readonly sent: HostFrame[] = []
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
  /** The frames of `type` sent so far. */
  of<T extends HostFrame['type']>(type: T): Extract<HostFrame, { type: T }>[] {
    return this.sent.filter((f): f is Extract<HostFrame, { type: T }> => f.type === type)
  }
  /** Waits for the reply to request `id`. */
  async reply(id: number): Promise<Extract<HostFrame, { type: 'reply' }>> {
    for (let i = 0; i < 100; i++) {
      const reply = this.of('reply').find(r => r.id === id)
      if (reply !== undefined) return reply
      await new Promise(resolve => setTimeout(resolve, 1))
    }
    throw new Error(`no reply to ${id}`)
  }
}

/** A session's log, its live tail, and what was done to it. */
export interface FakeSession {
  summary: SessionSummary
  events: SessionEvent[]
  queue?: { id: string; placement: 'queued'; rpcId?: string }[]
}

export interface Fake {
  host: Host
  link: FakeLink
  /** Calls made to DSH, by name, with their requests. */
  calls: { name: string; request: unknown }[]
  /** Writes an event to a session's log, as DSH does while the session is followed. */
  write(sessionId: string, event: SessionEvent): void
  agent: Agent
  /**
   * What DSH's window does with a decision the plugin dispatched again: by default it shows its
   * card and nobody answers there.
   */
  window: (name: string, request: { signal?: AbortSignal }, last: () => Promise<unknown>) => Promise<unknown>
}

export function fake(sessions: FakeSession[], pinned: string[] = [], archived: string[] = []): Fake {
  const calls: Fake['calls'] = []
  const tails = new Map<string, ((event: SessionEvent) => void)[]>()
  const byId = new Map(sessions.map(s => [s.summary.sessionId, s]))
  const selection = { provider: 'deepseek-official', model: 'deepseek-flash', reasoningEffort: undefined as string | undefined }
  const agent: Agent = {
    session: { id: 's1', header: { cwd: '/work/demo' } },
    status: 'idle',
    model: {
      current: () => ({ ...selection }),
      select: s => {
        calls.push({ name: 'select', request: s })
        Object.assign(selection, { reasoningEffort: undefined }, s)
      },
    },
  }
  const page = (id: string, before: number | undefined, through: number | undefined, max: number | undefined) => {
    const log = byId.get(id)?.events ?? []
    const end = Math.min(through === undefined ? log.length : through + 1, before ?? Infinity)
    // Each fake message is one event: a page of `max` messages is `max` events.
    const start = Math.max(0, end - (max ?? 50))
    return { records: log.slice(start, end).map(event => ({ type: 'event' as const, event })), hasMore: start > 0, cursor: log.length - 1 }
  }
  const ctx: Context = {
    sessionController: {
      list: async () => ({ items: sessions.map(s => s.summary) }),
      search: async request => {
        calls.push({ name: 'search', request })
        return { items: [{ sessionId: 'child', snippet: 'x' }, { sessionId: 's1', snippet: 'y' }, { sessionId: 'gone', snippet: 'z' }] }
      },
      create: async request => {
        calls.push({ name: 'create', request })
        return { sessionId: 's-new' }
      },
      prompt: async request => {
        calls.push({ name: 'prompt', request })
        return { accepted: true }
      },
      updateQueue: async request => {
        calls.push({ name: 'updateQueue', request })
        return { accepted: true }
      },
      cancel: request => {
        calls.push({ name: 'cancel', request })
        return { accepted: true }
      },
      events: async (request, _signal) => page(request.address.sessionId, request.beforeSeq, request.throughSeq, request.maxMessages),
      follow: (request, signal) => ({
        [Symbol.asyncIterator]: () => {
          const id = request.address.sessionId
          const window = page(id, undefined, undefined, request.maxMessages ?? 3)
          const queued: FollowFrame[] = [{ type: 'snapshot', ...window }]
          let wake: (() => void) | undefined
          const tail = (event: SessionEvent) => {
            queued.push({ type: 'event', event })
            wake?.()
          }
          tails.set(id, [...(tails.get(id) ?? []), tail])
          signal.addEventListener('abort', () => wake?.())
          return {
            next: async (): Promise<IteratorResult<FollowFrame>> => {
              while (queued.length === 0 && !signal.aborted) await new Promise<void>(resolve => (wake = resolve))
              if (signal.aborted) return { done: true, value: undefined }
              return { done: false, value: queued.shift()! }
            },
          }
        },
      }),
      state: async () => ({ running: true, queue: byId.get('s1')?.queue ?? [], pendingInput: [] }),
      attachment: async request => ({ attachment: request.attachment, data: `bytes of ${request.attachment.attachmentId}` }),
      modelCatalog: async () => CATALOG,
      resolveAgent: async sessionId => (byId.has(sessionId) || sessionId === 's-new' ? { agent } : { error: { message: 'No such session' } }),
    },
    commands: {
      list: () => [
        { name: 'compact', description: 'Compact the conversation' },
        { name: 'permission', description: 'Change the permission preset', input: { hint: '<preset>' } },
      ],
      find: (_agent, name) => (['compact', 'permission', 'plan'].includes(name) ? {} : undefined),
      execute: async (_agent, line) => {
        calls.push({ name: 'execute', request: line })
        if (line === '/permission yolo') return { result: { kind: 'error', text: 'Unknown preset yolo' } }
        return { result: { kind: 'success' } }
      },
    },
    permissionPresets: {
      catalog: () => ({ options: PRESETS, defaultPreset: 'workspace-write' }),
      current: () => 'workspace-write',
    },
    get: (name: string) => {
      if (name === 'agents') return { get: (id: string) => (id === 's1' ? agent : undefined), list: () => [agent] }
      if (name === 'workspaceRegistry') return { pinnedSessionIds: pinned, archivedSessionIds: archived }
      if (name === 'tokenMeter') return { contextPressure: () => ({ pressureTokens: 5000, contextWindow: 1_048_576 }) }
      if (name === 'sessionProjections') {
        return { snapshot: () => ({ values: { contextBreakdown: { systemTokens: 1000, toolsTokens: 1500, messageTokens: 2500 } } }) }
      }
      return undefined
    },
    on: () => () => {},
    waterfall: (_carrier: object, name: string, request: { signal?: AbortSignal }, last: () => Promise<unknown>) =>
      result.window(name, request, last),
    effect: () => {},
    logger: () => ({ info: () => {}, warn: () => {}, debug: () => {} }),
  }
  const link = new FakeLink()
  const about = { version: '0.2.2-rc.5', plugin: '0.1.0', launch: { type: 'mac_app' as const, bundle_id: 'com.deepseek.dsh' } }
  const host = new Host(ctx, ctx.logger('aeon'), about, events => {
    link.events = events
    return link
  })
  const write = (sessionId: string, event: SessionEvent) => {
    byId.get(sessionId)?.events.push(event)
    for (const tail of tails.get(sessionId) ?? []) tail(event)
  }
  const result: Fake = { host, link, calls, write, agent, window: () => new Promise(() => {}) }
  return result
}

/** A person's message as DSH logs it. */
export function said(seq: number, text: string): SessionEvent {
  return { type: 'user/message', seq, time: 1764700000000 + seq, data: { content: [{ type: 'text', text }], source: { kind: 'user' } } }
}

export function summary(id: string, more: Partial<SessionSummary> = {}): SessionSummary {
  return { sessionId: id, updatedAt: 1764700000000, running: false, blank: false, cwd: '/work/demo', ...more }
}
