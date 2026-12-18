// The agent host protocol and the timeline, as `proto/src/host.rs` and `proto/src/timeline.rs`
// in the daemon have them: what this plugin writes to aeond over agents.sock and what it reads.
// A field the Rust side leaves out when empty is optional here.

export const PROTOCOL = 1

// MARK: The timeline

export interface Record {
  line: number
  time?: string
  items?: Item[]
  meta?: Meta
}

export interface Meta {
  cwd?: string
  branch?: string
  context_tokens?: number
  compacted?: { pre_tokens?: number }
}

export type Item =
  | { type: 'user'; text: string; pictures?: Picture[] }
  | { type: 'text'; text: string }
  | { type: 'thinking'; text: string }
  | { type: 'call'; id: string; tool: Tool }
  | ({ type: 'result' } & CallResult)
  | { type: 'notice'; notice: Notice }
  | { type: 'task_ended'; call: string; status: TaskStatus; exit_code?: number }
  | { type: 'turn_error'; kind: string; text: string }
  | { type: 'turn_ended'; duration_ms: number }

export interface Picture {
  index: number
  width?: number
  height?: number
}

export interface CallResult {
  call: string
  error?: boolean
  output: string
  hunks?: Hunk[]
  pictures?: Picture[]
  answers?: { question: string; answer?: string }[]
  background?: boolean
}

export interface Hunk {
  old_start: number
  old_count: number
  new_start: number
  new_count: number
  lines: string[]
}

export type Notice =
  | { kind: 'interrupted' }
  | { kind: 'compacted' }
  | { kind: 'command_output'; text: string }
  | { kind: 'task'; name?: string; status: TaskStatus }
  | { kind: 'report'; from?: string }

export type TaskStatus = 'finished' | 'failed' | 'stopped'

export type Subject = { path: string } | { text: string }

export type Tool = {
  name: string
  subject?: Subject
  args?: { [key: string]: unknown }
} & ToolKind

export type ToolKind =
  | { kind: 'command'; command: string; description?: string; background?: boolean }
  | { kind: 'task_control'; action: 'output' | 'stop'; target: 'command' | 'task' }
  | { kind: 'read' }
  | { kind: 'edit'; edits?: { old: string; new: string }[] }
  | { kind: 'write'; content: string }
  | { kind: 'search' }
  | { kind: 'fetch' }
  | { kind: 'web_search' }
  | { kind: 'agent'; agent?: string; description?: string; background?: boolean }
  | { kind: 'todo'; items: PlanItem[] }
  | { kind: 'question'; questions: Question[] }
  | { kind: 'plan'; plan: string }
  | { kind: 'artifact' }
  | { kind: 'skill' }
  | { kind: 'message' }
  | { kind: 'internal' }
  | { kind: 'other' }

export interface PlanItem {
  text: string
  active_text?: string
  status: 'pending' | 'in_progress' | 'done'
}

export interface Question {
  question: string
  header?: string
  options?: { label: string; description?: string }[]
  multi_select?: boolean
}

// MARK: Decisions

export interface Ask {
  kind: 'permission' | 'questions' | 'plan'
  offers: Offer[]
}

export type Offer =
  | { type: 'allow' }
  | { type: 'allow_always'; scope: string }
  | { type: 'deny'; note?: boolean }
  | { type: 'answers' }
  | { type: 'approve'; modes?: string[] }
  | { type: 'revise' }

export type Reply =
  | { type: 'allow' }
  | { type: 'allow_always'; scope: string }
  | { type: 'deny'; message?: string }
  | { type: 'answers'; answers: { question: string; picked?: string[]; text?: string }[] }
  | { type: 'approve'; mode?: string }
  | { type: 'revise'; message?: string }
  | { type: 'pass' }

// MARK: Catalogs

export interface AgentInfo {
  id: string
  name: string
  product?: string
  short?: string
  modes: AgentMode[]
  raises_open?: boolean
  workspaces?: boolean
  default_mode?: string
}

export interface AgentMode {
  id: string
  kind: 'plan' | 'ask' | 'accept_edits' | 'auto' | 'bypass' | 'dont_ask' | 'other'
  title: string
  description?: string
  rank?: number
  offered?: boolean
}

export interface ModelOption {
  value: string
  is_default?: boolean
  more?: boolean
  display_name: string
  /** The name without its maker's, where the apps have little room. */
  short_name?: string
  description: string
  /** The model the entry stands for now: the default's names a model of the list. */
  resolved_model?: string
  effort_levels?: string[]
  default_effort?: string
}

export interface SlashCommand {
  name: string
  description: string
  argument_hint?: string
}

export interface Settings {
  mode?: string
  model?: string
  effort?: string
  sets_mode?: boolean
}

// MARK: The host protocol

export interface HostSession {
  id: string
  cwd?: string
  title?: string
  last_prompt?: string
  updated_at_ms: number
  pinned?: number
  can_pin?: boolean
  last_error?: string
  state?: SessionState
}

export interface SessionState {
  hook_control?: 'ready' | 'stopping'
  external_queue?: { id: string; text: string; now?: boolean; at: number }[]
  busy?: boolean
  busy_since_ms?: number
  compacting_since_ms?: number
  waiting_for?: string
  settings?: Settings
}

export interface HostDecision {
  session: string
  id: string
  call?: string
  parent_call?: string
  tool_name: string
  input: unknown
  tool: Tool
  ask: Ask
  reason?: string
  beside?: boolean
}

export interface MessageHit {
  session_id: string
  line: number
  role: string
  snippet: string
  ranges: [number, number][]
}

export type HostFrame =
  | {
      type: 'hello'
      agent: AgentInfo
      version: string
      plugin: string
      protocol: number
      launch?: { type: 'mac_app'; bundle_id: string }
    }
  | { type: 'sessions'; sessions?: HostSession[]; removed?: string[]; full?: boolean }
  | { type: 'state'; session: string; state: SessionState }
  | { type: 'records'; follow: number; records: Record[] }
  | { type: 'follow_ended'; follow: number; error?: string }
  | ({ type: 'decision' } & HostDecision)
  | { type: 'settled'; session: string; id: string }
  | { type: 'context'; session: string; tokens?: number; window: number; parts?: ContextParts; compact_at?: number }
  | { type: 'models'; models: ModelOption[] }
  | { type: 'commands'; cwd: string; commands: SlashCommand[] }
  | { type: 'reply'; id: number; error?: string; value?: unknown }

export interface ContextParts {
  system: number
  tools: number
  messages: number
}

export type QueueAction = { type: 'edit'; text: string } | { type: 'remove' } | { type: 'steer' }

export type HostRequest =
  | { type: 'follow'; follow: number; session: string; from_line?: number; tail?: number }
  | { type: 'history'; session: string; before_line: number; limit: number }
  | { type: 'prompt'; session: string; message: string; text: string; now?: boolean }
  | { type: 'queue'; session: string; message: string; action: QueueAction }
  | { type: 'pin'; session: string; pinned: boolean; position?: { before?: string } }
  | { type: 'cancel'; session: string }
  | { type: 'compact'; session: string }
  | { type: 'set_mode'; session: string; mode: string }
  | { type: 'set_model'; session: string; model?: string; effort?: string }
  | { type: 'create'; cwd: string; message: string; text: string; mode?: string; model?: string; effort?: string }
  | { type: 'image'; session: string; line: number; index: number }
  | { type: 'search'; query: string; session?: string; limit?: number }

export type DaemonFrame =
  | { type: 'welcome'; daemon: string; protocol: number }
  | { type: 'request'; id: number; request: HostRequest }
  | { type: 'decide'; session: string; id: string; reply: Reply }
  | { type: 'unfollow'; follow: number }
