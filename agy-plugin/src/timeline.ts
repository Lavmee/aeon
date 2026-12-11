// Antigravity's `transcript.jsonl` translated into Aeon timeline records, keyed by 0-based file
// line index (never `step_index`, which can arrive out of order during parallel tool steps).

import type { CallResult, Item, Meta, Picture, Record } from './protocol.ts'
import { type Args, decodeArgs, toolOf } from './tools.ts'

export interface TranscriptMedia {
  mime_type?: string
  uri?: string
}

export interface TranscriptToolCall {
  name: string
  args?: Args
}

export interface TranscriptEntry {
  step_index?: number
  source?: string
  type: string
  status?: string
  created_at?: string
  content?: string
  thinking?: string
  model?: string
  input_tokens?: number
  cache_read_tokens?: number
  output_tokens?: number
  tool_calls?: TranscriptToolCall[]
  media?: TranscriptMedia[]
  error?: string
  truncated_fields?: string[]
}

interface PendingCall {
  id: string
  name: string
}

const USER_REQUEST_RE = /<USER_REQUEST>\r?\n?([\s\S]*?)\r?\n?<\/USER_REQUEST>/
const METADATA_TAG_RE = /<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>[\s\S]*?<\/(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>/g
const TIMESTAMPS_RE = /^(?:Created At|Completed At): [^\n]*\n?/gm

/**
 * Strips Antigravity's XML framing (`<USER_REQUEST>`, `<ADDITIONAL_METADATA>`,
 * `<USER_SETTINGS_CHANGE>`) from `USER_INPUT.content`.
 */
export function cleanUserInput(raw: string): string {
  const match = USER_REQUEST_RE.exec(raw)
  if (match) return match[1]!.trim()
  return raw.replace(METADATA_TAG_RE, '').trim()
}

/** Strips leading `Created At:` / `Completed At:` headers from `GENERIC.content`. */
export function cleanToolOutput(raw: string): string {
  return raw.replace(TIMESTAMPS_RE, '').replace(/^\n+/, '')
}

/** Maps an Antigravity error text to Aeon's error kinds. */
export function errorKind(text: unknown): string {
  if (typeof text !== 'string' || text === '') return 'unknown'
  const lower = text.toLowerCase()
  if (lower.includes('429') || lower.includes('rate limit') || lower.includes('resource_exhausted') || lower.includes('too many requests')) {
    return 'rate_limit'
  }
  if (lower.includes('401') || lower.includes('403') || lower.includes('unauthenticated') || lower.includes('sign in') || lower.includes('credential')) {
    return 'authentication_failed'
  }
  if (lower.includes('quota') || lower.includes('billing') || lower.includes('402')) {
    return 'billing_error'
  }
  if (/\b5\d\d\b/.test(lower) || lower.includes('internal') || lower.includes('unavailable') || lower.includes('timeout')) {
    return 'server_error'
  }
  return 'unknown'
}

/** Extracts `image/*` attachments from a transcript line, in the order `Picture.index` numbers them. */
export function imagesOf(entry: TranscriptEntry): { uri: string; mediaType: string }[] {
  const out: { uri: string; mediaType: string }[] = []
  for (const item of entry.media ?? []) {
    if (typeof item.uri !== 'string' || item.uri === '') continue
    const mediaType = typeof item.mime_type === 'string' && item.mime_type.startsWith('image/') ? item.mime_type : undefined
    if (mediaType !== undefined) out.push({ uri: item.uri, mediaType })
  }
  return out
}

function picturesOf(entry: TranscriptEntry): Picture[] {
  return imagesOf(entry).map((_, index) => ({ index }))
}

function contextTokensOf(entry: TranscriptEntry): number | undefined {
  if (typeof entry.input_tokens !== 'number' && typeof entry.cache_read_tokens !== 'number') return undefined
  return (entry.input_tokens ?? 0) + (entry.cache_read_tokens ?? 0)
}

/**
 * Translates `transcript.jsonl` entries in file order, pairing `PLANNER_RESPONSE.tool_calls` with
 * the subsequent `GENERIC` tool result lines via a FIFO queue.
 */
export class Translator {
  private readonly pending: PendingCall[] = []
  private readonly cwd: string | undefined
  lastModel: string | undefined
  lastContextTokens: number | undefined
  lastError: string | undefined

  constructor(cwd?: string) {
    this.cwd = cwd
  }

  record(line: number, entry: TranscriptEntry): Record {
    const items = this.items(line, entry)
    const record: Record = { line }
    const meta = this.meta(entry, items)
    if (items.length > 0) {
      if (typeof entry.created_at === 'string' && entry.created_at !== '') {
        record.time = entry.created_at
      }
      record.items = items
    }
    if (meta !== undefined) record.meta = meta
    return record
  }

  private items(line: number, entry: TranscriptEntry): Item[] {
    switch (entry.type) {
      case 'USER_INPUT': {
        if (entry.source !== undefined && entry.source !== 'USER_EXPLICIT') return []
        const text = typeof entry.content === 'string' ? cleanUserInput(entry.content) : ''
        const pictures = picturesOf(entry)
        if (text === '' && pictures.length === 0) return []
        this.lastError = undefined
        return [{ type: 'user', text, ...(pictures.length > 0 ? { pictures } : {}) }]
      }

      case 'PLANNER_RESPONSE': {
        const items: Item[] = []
        if (typeof entry.model === 'string' && entry.model !== '') this.lastModel = entry.model
        if (typeof entry.thinking === 'string' && entry.thinking.trim() !== '') {
          items.push({ type: 'thinking', text: entry.thinking })
        }
        if (typeof entry.content === 'string' && entry.content.trim() !== '') {
          items.push({ type: 'text', text: entry.content })
        }
        const calls = entry.tool_calls ?? []
        const stepId = entry.step_index ?? line
        calls.forEach((call, index) => {
          const id = `s${stepId}-${index}`
          const args = decodeArgs(call.args)
          this.pending.push({ id, name: call.name })
          items.push({ type: 'call', id, tool: toolOf(call.name, args) })
        })
        return items
      }

      case 'GENERIC': {
        const call = this.pending.shift()
        const callId = call?.id ?? `g${entry.step_index ?? line}`
        const isError = (typeof entry.error === 'string' && entry.error !== '') || entry.status === 'ERROR'
        const rawOutput = typeof entry.content === 'string' ? cleanToolOutput(entry.content) : ''
        const output = isError && typeof entry.error === 'string' && entry.error !== ''
          ? (rawOutput !== '' ? `${entry.error}\n${rawOutput}` : entry.error)
          : rawOutput
        const pictures = picturesOf(entry)
        const result: CallResult = { call: callId, output }
        if (isError) result.error = true
        if (pictures.length > 0) result.pictures = pictures
        if (call?.name === 'write_file' && !isError) result.hunks = []
        return [{ type: 'result', ...result }]
      }

      case 'CHECKPOINT': {
        const tokens = contextTokensOf(entry)
        if (tokens !== undefined) this.lastContextTokens = tokens
        return [{ type: 'notice', notice: { kind: 'compacted' } }]
      }

      case 'ERROR_MESSAGE': {
        const text = typeof entry.error === 'string' && entry.error !== ''
          ? entry.error
          : (typeof entry.content === 'string' ? entry.content : 'Error')
        const kind = errorKind(text)
        this.lastError = kind
        return [{ type: 'turn_error', kind, text }]
      }

      default:
        return []
    }
  }

  private meta(entry: TranscriptEntry, items: Item[]): Meta | undefined {
    const meta: Meta = {}
    if (entry.type === 'PLANNER_RESPONSE') {
      const tokens = contextTokensOf(entry)
      if (tokens !== undefined) {
        this.lastContextTokens = tokens
        meta.context_tokens = tokens
      }
    }
    if (entry.type === 'CHECKPOINT') {
      meta.compacted = {}
    }
    if (entry.type === 'USER_INPUT' && items.length > 0 && this.cwd !== undefined) {
      meta.cwd = this.cwd
    }
    return Object.keys(meta).length > 0 ? meta : undefined
  }
}
