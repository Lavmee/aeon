// What this plugin uses of DeepSeek Harness, as its packages declare it (0.2.2): the plugin
// imports nothing of DSH at run time, so its types are restated here as far as it reads them.

export type JsonValue = unknown

/** One event of a session's log: `seq` counts from 0 without gaps. */
export interface SessionEvent {
  type: string
  seq: number
  time: number
  data: any
  surfaceOp?: unknown
}

export interface ImageRef {
  attachmentId: string
  mediaType: string
  bytes: number
  width: number
  height: number
  name?: string
}

export type ContentBlock =
  | { type: 'text'; text: string }
  | { type: 'reasoning'; text: string }
  | { type: 'image'; attachment: ImageRef; offloaded?: true }
  | { type: 'file'; attachment: { name: string } }
  | { type: 'tool-call'; id: string; name: string; arguments: string }
  | { type: string; [key: string]: unknown }

export interface SessionSummary {
  agentAvailable?: boolean
  sessionId: string
  updatedAt: number
  running: boolean
  blank: boolean
  parentSessionId?: string
  origin?: 'subagent'
  cwd?: string
  projections?: { values?: { title?: string | null } }
}

export interface SessionAddress {
  kind: 'session'
  sessionId: string
}

export interface HistoryRecord {
  type: 'event'
  event: SessionEvent
}

export type FollowFrame =
  | { type: 'snapshot'; cursor: number; records: HistoryRecord[]; hasMore: boolean }
  | HistoryRecord
  | { type: 'assistant-stream' }

export interface QueuedItem {
  id: string
  placement: 'queued' | 'steering' | 'context'
  rpcId?: string
}

export interface ModelSelection {
  provider: string
  model: string
  reasoningEffort?: string
}

export interface ModelCatalog {
  default: ModelSelection
  groups: {
    id: string
    name: string
    models: {
      id: string
      name: string
      description?: string
      reasoning?: { efforts: { id: string; name: string }[]; defaultEffort?: string }
    }[]
  }[]
}

export interface SessionController {
  list(request: object, signal: AbortSignal): Promise<{ items: SessionSummary[] }>
  search(request: { query: string }, signal: AbortSignal): Promise<{ items: { sessionId: string; snippet: string }[] }>
  create(request: { cwd: string }): Promise<{ sessionId: string }>
  prompt(
    request: { requestId: string; sessionId: string; mode: 'queue' | 'steer'; content: { type: 'text'; text: string }[] },
    signal: AbortSignal,
  ): Promise<unknown>
  updateQueue(request: {
    sessionId: string
    itemId: string
    action: { kind: 'edit'; content: { type: 'text'; text: string }[] } | { kind: 'remove' } | { kind: 'steer' }
  }): Promise<unknown>
  cancel(request: { sessionId: string }): unknown
  events(
    request: { address: SessionAddress; beforeSeq?: number; throughSeq?: number; maxMessages?: number },
    signal: AbortSignal,
  ): Promise<{ records: HistoryRecord[]; hasMore: boolean; cursor: number }>
  follow(request: { address: SessionAddress; maxMessages?: number }, signal: AbortSignal): AsyncIterable<FollowFrame>
  state(
    request: { sessionId: string },
    signal: AbortSignal,
  ): Promise<{ running: boolean; queue: readonly QueuedItem[] | null; pendingInput: readonly string[] }>
  attachment(request: { sessionId: string; attachment: ImageRef }): Promise<{ attachment: ImageRef; data: string }>
  modelCatalog(): Promise<ModelCatalog>
  resolveAgent(sessionId: string): Promise<{ agent: Agent } | { error: { message?: string } }>
}

export interface Session {
  id: string
  /** The folder it was created in. */
  header?: { cwd?: string }
}

export interface Agent {
  session: Session
  status: 'idle' | 'running'
  model: { current(): ModelSelection | undefined; select(selection: ModelSelection): void }
}

/** The live agents of the host's sessions (`ctx.agents`). */
export interface Agents {
  get(sessionId: string): Agent | undefined
  list(): Agent[]
}

export interface CommandRuntime {
  list(agent: Agent): readonly { name: string; description: string; input?: { hint: string } }[]
  find(agent: Agent, name: string): unknown
  execute(
    agent: Agent,
    line: string,
    attachments: readonly unknown[],
    signal: AbortSignal,
  ): Promise<{ result: { kind: 'success' | 'error'; text?: string } } | undefined>
}

export interface PermissionPresets {
  catalog(): { options: readonly { value: string; name: string; description?: string }[]; defaultPreset: string }
  current(session: Session): string
}

export interface TokenMeter {
  contextPressure(session: Session): { pressureTokens?: number; contextWindow?: number }
}

export interface Projections {
  snapshot(session: Session, keys: string[]): { values: { [key: string]: any } }
}

/** The sidebar's lists: pinned sessions most recently pinned first. */
export interface WorkspaceRegistry {
  archivedSessionIds: readonly string[]
  pinnedSessionIds: readonly string[]
}

export interface ApprovalRequest {
  agent: Agent
  toolName: string
  callId?: string
  reason?: string
  displayReason?: { en: string; [locale: string]: string }
  signal?: AbortSignal
}

export type ApprovalOutcome = 'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'

export interface QuestionItem {
  id: string
  question: string
  detail?: string
  header?: string
  options?: { label: string; description?: string }[]
  multiSelect?: boolean
  intent?:
    | { kind: 'plan-review'; approve: string; callId?: string }
    | { kind: 'approval'; approve: string; reject: string; always?: string; subject?: { name: string } }
}

export interface QuestionsRequest {
  questions: QuestionItem[]
  agent?: Agent
  signal?: AbortSignal
  wait?: { callId: string; timed?: boolean }
}

export interface QuestionsAnswer {
  answers: { id: string; selected: string[]; custom?: string }[]
}

export interface Logger {
  info(format: string, ...args: unknown[]): void
  warn(format: string, ...args: unknown[]): void
  debug(format: string, ...args: unknown[]): void
}

/** The Cordis context of a plugin. */
export interface Context {
  sessionController: SessionController
  commands: CommandRuntime
  permissionPresets: PermissionPresets
  get(name: string): any
  on(name: string, listener: (...args: any[]) => any, options?: boolean | { prepend?: boolean; global?: boolean }): () => void
  waterfall(thisArg: object, name: string, ...args: unknown[]): Promise<any>
  effect(setup: () => () => void): void
  logger(name: string): Logger
}
