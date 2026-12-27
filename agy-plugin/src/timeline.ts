// Antigravity's `transcript.jsonl` translated into Aeon timeline records, keyed by 0-based file
// line index (never `step_index`, which can arrive out of order during parallel tool steps).

import { selectedModelId } from './catalog.ts'
import type { CallResult, Item, Meta, ModelOption, Picture, Record } from './protocol.ts'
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
  questions?: string[]
}

/** The transcript numbers answers from one, including when an answer spans several lines. */
function answersOf(questions: string[], output: string): CallResult['answers'] {
  const answers = []
  for (const match of output.matchAll(/(?:^|\n)A(\d+):[ \t]*([\s\S]*?)(?=\nA\d+:|$)/g)) {
    const question = questions[Number(match[1]) - 1]
    const answer = match[2]?.trim()
    if (question && answer) answers.push({ question, answer })
  }
  return answers.length ? answers : undefined
}

const USER_REQUEST_RE = /<USER_REQUEST>\r?\n?([\s\S]*?)\r?\n?<\/USER_REQUEST>/
const METADATA_TAG_RE = /<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>[\s\S]*?<\/(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>/g
const TIMESTAMPS_RE = /^(?:Created At|Completed At): [^\n]*\n?/gm

function modelSelection(content: string, models: readonly ModelOption[]): string | undefined {
  // Ignore examples of settings changes quoted inside the user's request.
  const end = content.lastIndexOf('</USER_REQUEST>')
  if (end < 0) return undefined
  const metadata = content.slice(end + '</USER_REQUEST>'.length)
  const match = /<USER_SETTINGS_CHANGE>\s*The user changed setting `Model Selection` from .+? to (.+?)\.(?:\s|<)/.exec(metadata)
  return match ? selectedModelId(models, match[1]!) : undefined
}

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
  private readonly models: readonly ModelOption[]
  private needsModel = true
  lastModel: string | undefined
  lastContextTokens: number | undefined
  lastError: string | undefined

  constructor(cwd?: string, models: readonly ModelOption[] = []) {
    this.cwd = cwd
    this.models = models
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
        const content = typeof entry.content === 'string' ? entry.content : ''
        const selected = modelSelection(content, this.models)
        this.needsModel = selected === undefined
        if (selected !== undefined) this.lastModel = selected
        const text = cleanUserInput(content)
        const pictures = picturesOf(entry)
        if (text === '' && pictures.length === 0) return []
        this.lastError = undefined
        return [{ type: 'user', text, ...(pictures.length > 0 ? { pictures } : {}) }]
      }

      case 'PLANNER_RESPONSE': {
        const items: Item[] = []
        // Later steps can run on workers. Only the first model can stand in for a missing selection.
        if (this.needsModel && typeof entry.model === 'string' && entry.model !== '' && entry.model !== 'gemini-flash-worker-agy') {
          this.lastModel = entry.model
          this.needsModel = false
        }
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
          const tool = toolOf(call.name, decodeArgs(call.args))
          const questions = tool.kind === 'question' ? tool.questions.map(q => q.question) : undefined
          this.pending.push({ id, name: call.name, questions })
          items.push({ type: 'call', id, tool })
        })
        return items
      }

      case 'GENERIC': {
        const rawOutput = typeof entry.content === 'string' ? cleanToolOutput(entry.content) : ''
        // Other tools in the same batch can finish while the question waits on the person.
        const isAnswer = /^(?:Duration: [^\n]*\n)?A\d+:/.test(rawOutput)
        const index = this.pending.findIndex(c => (c.questions !== undefined) === isAnswer)
        const [call] = this.pending.splice(Math.max(0, index), 1)
        const callId = call?.id ?? `g${entry.step_index ?? line}`
        const isError = (typeof entry.error === 'string' && entry.error !== '') || entry.status === 'ERROR'
        const output = isError && typeof entry.error === 'string' && entry.error !== ''
          ? (rawOutput !== '' ? `${entry.error}\n${rawOutput}` : entry.error)
          : rawOutput
        const pictures = picturesOf(entry)
        const result: CallResult = { call: callId, output }
        if (call?.questions && !isError) {
          const answers = answersOf(call.questions, output)
          if (answers) result.answers = answers
        }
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
