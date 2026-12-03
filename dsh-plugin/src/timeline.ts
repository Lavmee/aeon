// A DeepSeek Harness session as the timeline has it: one record per event of the session's log,
// numbered by the event's `seq`, which counts from 0 without gaps. An event with nothing to draw
// (a step's start, a request's header, the queue's changes) is an empty record, so that the
// numbers stay the log's.

import type { ContentBlock, ImageRef, SessionEvent } from './dsh.ts'
import type { CallResult, Item, Meta, Picture, Record, TaskStatus } from './protocol.ts'
import { parseArgs, toolOf } from './tools.ts'

type Args = { [key: string]: unknown }

/** The user messages a person wrote, rather than context the agent put in. */
export const SAID: ReadonlySet<unknown> = new Set(['user', 'retry'])
/** User messages that are another agent's report. */
const REPORTS = new Set(['subagent-settled', 'agent-message', 'team-message'])

/**
 * Reads a session's events in order. It keeps the calls it has seen, to read their results by
 * them: a page of history that starts past a call reads its result as plain output.
 */
export class Translator {
  private readonly calls = new Map<string, { name: string; args: Args }>()
  /** When each turn under way started, by its number, in DSH's time of the event. */
  private readonly turns = new Map<number, number>()
  /** The session's folder: where it was created, then where the agent moved. */
  private cwd: string | undefined

  constructor(cwd?: string) {
    this.cwd = cwd
  }

  /** A call this translator has seen, by its id. */
  call(id: string): { name: string; args: Args } | undefined {
    return this.calls.get(id)
  }

  record(event: SessionEvent): Record {
    const items = this.items(event)
    const record: Record = { line: event.seq }
    const meta = this.meta(event, items)
    if (items.length > 0) {
      record.time = new Date(event.time).toISOString()
      record.items = items
    }
    if (meta !== undefined) record.meta = meta
    return record
  }

  private items(event: SessionEvent): Item[] {
    const data = event.data ?? {}
    switch (event.type) {
      case 'user/message':
        return this.userMessage(data)
      case 'assistant/message':
        return this.assistantMessage(data.message?.content ?? [])
      case 'tool/call':
        this.calls.set(data.callId, { name: data.name, args: parseArgs(data.arguments) })
        return []
      case 'tool/result': {
        const message = data.message ?? {}
        return [this.result(message.toolCallId, message.content ?? [], message.isError === true, data.meta)]
      }
      case 'tool/ptc-dispatch-start': {
        const args = parseArgs(data.arguments)
        this.calls.set(data.subCallId, { name: data.name, args })
        return [{ type: 'call', id: data.subCallId, tool: toolOf(data.name, args) }]
      }
      case 'tool/ptc-dispatch':
        if (!this.calls.has(data.subCallId)) {
          this.calls.set(data.subCallId, { name: data.name, args: parseArgs(data.arguments) })
        }
        return [this.result(data.subCallId, data.content ?? [], data.isError === true, data.meta)]
      case 'turn/start':
        if (typeof data.turn === 'number') this.turns.set(data.turn, event.time)
        return []
      case 'turn/end': {
        const started = this.turns.get(data.turn)
        this.turns.delete(data.turn)
        // A page of history that starts past the turn's start can't tell how long it took.
        if (data.reason?.kind === 'completed' && started !== undefined) {
          return [{ type: 'turn_ended', duration_ms: Math.max(0, Math.round(event.time - started)) }]
        }
        return turnEnd(data.reason)
      }
      case 'command/run':
        // DSH keeps what followed the name as it was typed, the space after the name included.
        return [{ type: 'user', text: `/${data.name}${typeof data.args === 'string' ? data.args : ''}` }]
      case 'command/done':
        return typeof data.text === 'string' && data.text !== ''
          ? [{ type: 'notice', notice: { kind: 'command_output', text: data.text } }]
          : []
      case 'job/settled': {
        const status = jobStatus(data.status)
        const call = data.toolCall?.callId
        return typeof call === 'string'
          ? [{ type: 'task_ended', call, status }]
          : [{ type: 'notice', notice: { kind: 'task', ...(data.label ? { name: data.label } : {}), status } }]
      }
      default:
        return []
    }
  }

  private userMessage(message: any): Item[] {
    const content: ContentBlock[] = message.content ?? []
    const kind = message.source?.kind
    if (SAID.has(kind)) {
      const text = textOf(content)
      const pictures = picturesOf(content)
      if (text === '' && pictures.length === 0) return []
      return [{ type: 'user', text, ...(pictures.length > 0 ? { pictures } : {}) }]
    }
    if (kind === 'compact-checkpoint') return [{ type: 'notice', notice: { kind: 'compacted' } }]
    if (REPORTS.has(kind)) {
      const from = message.source?.name ?? message.source?.label
      return [{ type: 'notice', notice: { kind: 'report', ...(typeof from === 'string' ? { from } : {}) } }]
    }
    // Context the agent put in itself: the time, the folder, instructions, reminders.
    return []
  }

  private assistantMessage(content: ContentBlock[]): Item[] {
    const items: Item[] = []
    for (const block of content) {
      if (block.type === 'reasoning' && typeof block.text === 'string' && block.text.trim() !== '') {
        items.push({ type: 'thinking', text: block.text })
      } else if (block.type === 'text' && typeof block.text === 'string' && block.text.trim() !== '') {
        items.push({ type: 'text', text: block.text })
      } else if (block.type === 'tool-call') {
        const call = block as { id: string; name: string; arguments: string }
        const args = parseArgs(call.arguments)
        this.calls.set(call.id, { name: call.name, args })
        items.push({ type: 'call', id: call.id, tool: toolOf(call.name, args) })
      }
    }
    return items
  }

  private result(id: string, content: ContentBlock[], error: boolean, meta: any): Item {
    const output = textOf(content)
    const pictures = picturesOf(content)
    const result: CallResult = { call: id, output }
    if (error) result.error = true
    if (pictures.length > 0) result.pictures = pictures
    const call = this.calls.get(id)
    // DSH's diffs carry no line numbers, so an edit has no hunks; a file the call made has none
    // by the contract's own rule.
    if (call?.name === 'write' && meta?.operation === 'create' && !error) result.hunks = []
    if ((call?.name === 'bash' || call?.name === 'pwsh') && /background job \S+\]?$/.test(output.trim())) {
      result.background = true
    }
    if (call?.name === 'ask_user_question' && !error) {
      const answers = answersOf(output, call.args)
      if (answers !== undefined) result.answers = answers
    }
    return { type: 'result', ...result }
  }

  private meta(event: SessionEvent, items: Item[]): Meta | undefined {
    const meta: Meta = {}
    if (event.type === 'assistant/message') {
      const usage = event.data?.usage
      if (usage !== undefined) meta.context_tokens = contextTokens(usage)
    }
    if (event.type === 'user/message' && event.data?.source?.kind === 'compact-checkpoint') meta.compacted = {}
    if (event.type === 'working-directory/change' && typeof event.data?.cwd === 'string') this.cwd = event.data.cwd
    // Where the session is, where it moved and with each message: a window of the log that starts
    // past the turn's start still says it.
    const says = event.type === 'turn/start' || event.type === 'working-directory/change' || (event.type === 'user/message' && items.length > 0)
    if (says && this.cwd !== undefined) meta.cwd = this.cwd
    return Object.keys(meta).length > 0 ? meta : undefined
  }
}

/** The pictures of an event's content, numbered in its order: what `Image` asks for by number. */
export function imagesOf(event: SessionEvent): ImageRef[] {
  const data = event.data ?? {}
  const content: ContentBlock[] =
    event.type === 'user/message'
      ? (data.content ?? [])
      : event.type === 'tool/result'
        ? (data.message?.content ?? [])
        : event.type === 'tool/ptc-dispatch'
          ? (data.content ?? [])
          : []
  return content.flatMap(block => (block.type === 'image' ? [(block as { attachment: ImageRef }).attachment] : []))
}

function picturesOf(content: ContentBlock[]): Picture[] {
  let index = 0
  return content.flatMap(block => {
    if (block.type !== 'image') return []
    const { width, height } = (block as { attachment: ImageRef }).attachment
    return [{ index: index++, width, height }]
  })
}

function textOf(content: ContentBlock[]): string {
  return content
    .flatMap(block => (block.type === 'text' && typeof block.text === 'string' ? [block.text] : []))
    .join('\n')
}

/** What the request that got this answer was given: the context's size then. */
export function contextTokens(usage: any): number {
  return (usage.inputTokens ?? 0) + (usage.cacheReadTokens ?? 0) + (usage.cacheWriteTokens ?? 0)
}

function turnEnd(reason: any): Item[] {
  switch (reason?.kind) {
    case 'aborted':
    case 'interrupted':
      return [{ type: 'notice', notice: { kind: 'interrupted' } }]
    case 'error':
      return [{ type: 'turn_error', kind: errorKind(reason.error?.code), text: reason.error?.message ?? '' }]
    default:
      return []
  }
}

/** A failure's code as the apps name errors, the names Claude Code gives the same failures. */
export function errorKind(code: unknown): string {
  switch (code) {
    case 'RATE_LIMIT':
      return 'rate_limit'
    case 'AUTH':
    case 'ACCOUNT_SIGN_IN_REQUIRED':
    case 'ACCOUNT_TOKEN_INVALID':
    case 'MISSING_CREDENTIAL':
      return 'authentication_failed'
    case 'QUOTA':
    case 'ACCOUNT_QUOTA':
      return 'billing_error'
    case 'SERVER':
      return 'server_error'
  }
  return typeof code === 'string' && /^HTTP_5\d\d$/.test(code) ? 'server_error' : 'unknown'
}

function jobStatus(status: unknown): TaskStatus {
  return status === 'failed' ? 'failed' : status === 'killed' ? 'stopped' : 'finished'
}

/** The answers in a question call's output, by the questions' words. */
function answersOf(output: string, args: Args): { question: string; answer?: string }[] | undefined {
  let parsed: any
  try {
    parsed = JSON.parse(output)
  } catch {
    return undefined
  }
  if (!Array.isArray(parsed?.answers)) return undefined
  const asked: any[] = Array.isArray(args.questions) ? args.questions : []
  return asked.flatMap(question => {
    if (typeof question?.question !== 'string') return []
    const answer = parsed.answers.find((a: any) => a?.id === question.id)
    const picked: string[] = Array.isArray(answer?.selected) ? answer.selected : []
    const words = [...picked, ...(typeof answer?.custom === 'string' && answer.custom !== '' ? [answer.custom] : [])]
    return [{ question: question.question, ...(words.length > 0 ? { answer: words.join(', ') } : {}) }]
  })
}
