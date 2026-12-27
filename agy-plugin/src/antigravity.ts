// Antigravity Desktop App backend: ConversationService HTTP+JSON, agentapi CLI, `agy models`,
// local `transcript.jsonl` files, and the cancel marker directory read by `PreInvocation`.

import { execFile } from 'node:child_process'
import { existsSync, readFileSync, watch } from 'node:fs'
import { mkdir, open, readFile, realpath, unlink, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { dirname, extname, join, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

import { parseModels } from './catalog.ts'
import { Projects } from './projects.ts'
import type { ModelOption } from './protocol.ts'
import { type Card, type Interaction, type Step, waitingCards } from './questions.ts'
import type { TranscriptEntry } from './timeline.ts'

const HTTP_TIMEOUT_MS = 15_000
const CLI_TIMEOUT_MS = 20_000
const FULL_TRANSCRIPT_LIMIT_BYTES = 20 * 1024 * 1024
const SAFE_ID_RE = /^[A-Za-z0-9_-]+$/
const LANGUAGE_SERVER = 'exa.language_server_pb.LanguageServerService'

export interface Conversation {
  id: string
  metadata?: {
    createTime?: string
    projectId?: string
    parentConversationId?: string
    rootConversationId?: string
    tags?: string[]
  }
  annotations?: {
    title?: string
    archived?: boolean
    pinned?: boolean
    starred?: boolean
  }
  state?: {
    summary?: string
    runState?: string
    updateTime?: string
  }
}

export interface ConversationMetadata {
  cwd?: string
  projectId?: string
}

export interface AntigravityBackend {
  appVersion(): string
  pluginVersion(): string
  listConversations(): Promise<Conversation[]>
  getConversation(id: string): Promise<Conversation>
  projectFor(cwd: string, known: ReadonlyMap<string, string>): Promise<string>
  createConversation(opts: { projectId: string; model?: string; prompt: string }): Promise<Conversation>
  getMetadata(id: string): Promise<ConversationMetadata>
  sendMessage(id: string, text: string, model?: string): Promise<void>
  waitingQuestions(id: string): Promise<Card[]>
  answerQuestions(id: string, interaction: Interaction): Promise<void>
  listModels(): Promise<ModelOption[]>
  readTranscript(id: string): Promise<TranscriptEntry[]>
  watchTranscript(id: string, onChange: () => void): () => void
  writeCancelMarker(id: string): Promise<void>
  clearCancelMarker(id: string): Promise<void>
  readImage(uri: string, allowedRoots: readonly string[]): Promise<{ media_type: string; data: string }>
}

export class LiveAntigravity implements AntigravityBackend {
  private readonly projects: Projects
  private readonly appDataDir: string
  private readonly cancelDir: string
  private readonly pluginVer: string

  constructor() {
    this.appDataDir = process.env.ANTIGRAVITY_APP_DATA_DIR ?? join(homedir(), '.gemini', 'antigravity')
    this.projects = new Projects(join(dirname(this.appDataDir), 'config', 'projects'))
    this.cancelDir = process.env.AEON_AGY_CANCEL_DIR ?? join(this.appDataDir, 'aeon-agy', 'cancel')
    this.pluginVer = readPluginVersion()
  }

  appVersion(): string {
    return process.env.ANTIGRAVITY_LS_VERSION ?? '0.0.0'
  }

  pluginVersion(): string {
    return this.pluginVer
  }

  async listConversations(): Promise<Conversation[]> {
    const all: Conversation[] = []
    let pageToken: string | undefined
    for (let page = 0; page < 3; page++) {
      const body: { [key: string]: unknown } = { pageSize: 100, includeArchived: false }
      if (pageToken !== undefined) body.pageToken = pageToken
      const res = await this.rpc<{ conversations?: Conversation[]; nextPageToken?: string }>('ListConversations', body)
      if (Array.isArray(res.conversations)) all.push(...res.conversations)
      if (!res.nextPageToken) break
      pageToken = res.nextPageToken
    }
    return all
  }

  async getConversation(id: string): Promise<Conversation> {
    const res = await this.rpc<{ conversation?: Conversation } & Conversation>('GetConversation', { conversationId: id })
    return res.conversation ?? res
  }

  projectFor(cwd: string, known: ReadonlyMap<string, string>): Promise<string> {
    return this.projects.forFolder(cwd, known)
  }

  async createConversation(opts: { projectId: string; model?: string; prompt: string }): Promise<Conversation> {
    const body: { [key: string]: unknown } = {
      projectId: opts.projectId,
      prompt: [{ text: opts.prompt }],
    }
    if (opts.model !== undefined) body.model = opts.model
    const res = await this.rpc<{ conversation?: Conversation } & Conversation>('CreateConversation', body)
    return res.conversation ?? res
  }

  async getMetadata(id: string): Promise<ConversationMetadata> {
    const { stdout } = await runCli(agentapiBin(), ['get-conversation-metadata', id])
    const parsed = JSON.parse(stdout) as {
      response?: {
        conversationMetadata?: {
          metadata?: {
            projectId?: string
            workspaceUris?: string[]
            workspaces?: { workspaceFolderAbsoluteUri?: string; gitRootAbsoluteUri?: string }[]
          }
        }
      }
    }
    const meta = parsed.response?.conversationMetadata?.metadata
    const uri = meta?.workspaces?.[0]?.workspaceFolderAbsoluteUri ?? meta?.workspaceUris?.[0]
    const cwd = uri ? uriToPath(uri) : undefined
    const projectId = typeof meta?.projectId === 'string' && meta.projectId !== '' ? meta.projectId : undefined
    return { ...(cwd === undefined ? {} : { cwd }), ...(projectId === undefined ? {} : { projectId }) }
  }

  async sendMessage(id: string, text: string, model?: string): Promise<void> {
    const args = ['send-message', '--as-user']
    if (model !== undefined) args.push(`--model=${model}`)
    args.push(id, text)
    await runCli(agentapiBin(), args)
  }

  async waitingQuestions(id: string): Promise<Card[]> {
    // The transcript stops changing while the desktop waits. Only ask the language server
    // for the latest batch of tools, and only when that batch includes a question.
    const planner = await questionStep(this.transcriptPath(id, false))
    if (planner === undefined) return []
    const { steps } = await this.rpc<{ steps?: Step[] }>(
      'GetCascadeTrajectorySteps', { cascadeId: id, stepOffset: planner }, LANGUAGE_SERVER,
    )
    return waitingCards(id, planner, steps ?? [])
  }

  async answerQuestions(id: string, interaction: Interaction): Promise<void> {
    await this.rpc('HandleCascadeUserInteraction', { cascadeId: id, interaction }, LANGUAGE_SERVER)
  }

  async listModels(): Promise<ModelOption[]> {
    try {
      const { stdout } = await runCli(agyBin(), ['models'])
      return parseModels(stdout)
    } catch {
      return parseModels('')
    }
  }

  async readTranscript(id: string): Promise<TranscriptEntry[]> {
    const path = this.transcriptPath(id, false)
    let raw: string
    try {
      raw = await readFile(path, 'utf8')
    } catch {
      return []
    }
    const entries = parseNdjson(raw)
    if (!entries.some(e => Array.isArray(e.truncated_fields) && e.truncated_fields.length > 0)) {
      return entries
    }
    const full = await this.readFullTranscript(id)
    if (full.length === 0) return entries
    return mergeTruncated(entries, full)
  }

  watchTranscript(id: string, onChange: () => void): () => void {
    const file = this.transcriptPath(id, false)
    const dir = dirname(file)
    const targetName = 'transcript.jsonl'
    let closed = false
    let watcher: { close(): void } | undefined
    let retryTimer: ReturnType<typeof setTimeout> | undefined

    const attach = () => {
      if (closed || watcher !== undefined) return
      const watchTarget = existsSync(file) ? file : existsSync(dir) ? dir : undefined
      if (watchTarget === undefined) {
        retryTimer = setTimeout(attach, 1_000)
        return
      }
      try {
        watcher = watch(watchTarget, (_event, filename) => {
          if (watchTarget === dir && filename !== null && filename !== targetName) return
          if (watchTarget === dir && existsSync(file)) {
            watcher?.close()
            watcher = undefined
            attach()
          }
          onChange()
        })
      } catch {
        retryTimer = setTimeout(attach, 1_000)
      }
    }

    attach()
    // Fallback poll covers atomic file replacements or delayed directory creation.
    const poll = setInterval(onChange, 1_000)
    return () => {
      closed = true
      clearTimeout(retryTimer)
      clearInterval(poll)
      watcher?.close()
    }
  }

  async writeCancelMarker(id: string): Promise<void> {
    assertSafeId(id)
    await mkdir(this.cancelDir, { recursive: true })
    await writeFile(join(this.cancelDir, id), `${Date.now()}\n`)
  }

  async clearCancelMarker(id: string): Promise<void> {
    if (!SAFE_ID_RE.test(id)) return
    try {
      await unlink(join(this.cancelDir, id))
    } catch {
      // Missing marker is normal.
    }
  }

  async readImage(uri: string, allowedRoots: readonly string[]): Promise<{ media_type: string; data: string }> {
    const rawPath = uriToPath(uri)
    const realFile = await realpath(rawPath)
    const roots = [this.appDataDir, ...allowedRoots]
    let allowed = false
    for (const root of roots) {
      try {
        const realRoot = await realpath(root)
        if (realFile === realRoot || realFile.startsWith(realRoot + sep)) {
          allowed = true
          break
        }
      } catch {
        // Ignore nonexistent roots.
      }
    }
    if (!allowed) throw new Error('Image path is outside allowed Antigravity folders')
    const bytes = await readFile(realFile)
    return {
      media_type: mimeForPath(realFile),
      data: Buffer.from(bytes).toString('base64'),
    }
  }

  private transcriptPath(id: string, full: boolean): string {
    assertSafeId(id)
    return join(this.appDataDir, 'brain', id, '.system_generated', 'logs', full ? 'transcript_full.jsonl' : 'transcript.jsonl')
  }

  private async readFullTranscript(id: string): Promise<TranscriptEntry[]> {
    try {
      const bytes = await readFile(this.transcriptPath(id, true))
      if (bytes.length > FULL_TRANSCRIPT_LIMIT_BYTES) return []
      return parseNdjson(new TextDecoder('utf-8').decode(bytes))
    } catch {
      return []
    }
  }

  private async rpc<T>(method: string, body: unknown, service = 'product.v1.ConversationService'): Promise<T> {
    const address = process.env.ANTIGRAVITY_LS_ADDRESS
    const token = process.env.ANTIGRAVITY_CSRF_TOKEN
    if (!address || !token) throw new Error('Antigravity language server environment is missing')
    const res = await fetch(`http://${address}/${service}/${method}`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Connect-Protocol-Version': '1',
        'x-antigravity-csrf-token': token,
      },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
    })
    if (!res.ok) {
      const detail = await res.text().catch(() => '')
      throw new Error(`Antigravity ${method} failed (${res.status})${detail ? `: ${detail.slice(0, 200)}` : ''}`)
    }
    return (await res.json()) as T
  }
}

// An active transcript can span many megabytes. Usually the last planner fits in one read.
async function questionStep(path: string): Promise<number | undefined> {
  const file = await open(path, 'r').catch(() => undefined)
  if (!file) return undefined
  try {
    const { size } = await file.stat()
    for (let length = Math.min(size, 32 * 1024); length > 0; length = Math.min(size, length * 2)) {
      const start = size - length
      const bytes = new Uint8Array(length)
      const { bytesRead } = await file.read(bytes, 0, length, start)
      const tail = new TextDecoder().decode(bytes.subarray(0, bytesRead))
      const entries = parseNdjson(start ? tail.slice(tail.indexOf('\n') + 1) : tail)
      const last = entries.findLast(e => e.type === 'PLANNER_RESPONSE' || e.type === 'USER_INPUT')
      if (last) return last.tool_calls?.some(c => c.name === 'ask_question') ? last.step_index : undefined
      if (start === 0) break
    }
  } finally {
    await file.close()
  }
}

function parseNdjson(raw: string): TranscriptEntry[] {
  const entries: TranscriptEntry[] = []
  for (const line of raw.split('\n')) {
    const trimmed = line.trim()
    if (trimmed === '') continue
    try {
      entries.push(JSON.parse(trimmed) as TranscriptEntry)
    } catch {
      // Ignore partially flushed trailing line.
    }
  }
  return entries
}

function mergeTruncated(compact: TranscriptEntry[], full: TranscriptEntry[]): TranscriptEntry[] {
  return compact.map((entry, idx) => {
    const fields = entry.truncated_fields
    if (!Array.isArray(fields) || fields.length === 0) return entry
    const atSameLine = full[idx]
    const matched =
      atSameLine !== undefined && atSameLine.step_index === entry.step_index && atSameLine.type === entry.type
        ? atSameLine
        : full.find(f => f.step_index === entry.step_index && f.type === entry.type)
    if (matched === undefined) return entry
    const merged: { [key: string]: unknown } = { ...entry }
    const source = matched as unknown as { [key: string]: unknown }
    for (const field of fields) {
      if (source[field] !== undefined) merged[field] = source[field]
    }
    return merged as unknown as TranscriptEntry
  })
}

function assertSafeId(id: string): void {
  if (!SAFE_ID_RE.test(id)) throw new Error(`Invalid conversation ID: ${id}`)
}

function uriToPath(uriOrPath: string): string {
  if (uriOrPath.startsWith('file://')) return fileURLToPath(uriOrPath)
  return resolve(uriOrPath)
}

function mimeForPath(filePath: string): string {
  switch (extname(filePath).toLowerCase()) {
    case '.jpg':
    case '.jpeg':
      return 'image/jpeg'
    case '.webp':
      return 'image/webp'
    case '.gif':
      return 'image/gif'
    default:
      return 'image/png'
  }
}

function agentapiBin(): string {
  const appData = process.env.ANTIGRAVITY_APP_DATA_DIR ?? join(homedir(), '.gemini', 'antigravity')
  const candidate = join(appData, 'bin', 'agentapi')
  return existsSync(candidate) ? candidate : 'agentapi'
}

function agyBin(): string {
  const candidate = join(homedir(), '.local', 'bin', 'agy')
  return existsSync(candidate) ? candidate : 'agy'
}

function runCli(bin: string, args: readonly string[]): Promise<{ stdout: string; stderr: string }> {
  return new Promise((resolvePromise, rejectPromise) => {
    execFile(bin, args, { timeout: CLI_TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        const msg = stderr.trim() || err.message
        rejectPromise(new Error(msg))
      } else {
        resolvePromise({ stdout, stderr })
      }
    })
  })
}

function readPluginVersion(): string {
  try {
    const manifestPath = fileURLToPath(new URL('../plugin.json', import.meta.url))
    const parsed = JSON.parse(readFileSync(manifestPath, 'utf8')) as { version?: string }
    return parsed.version ?? '0.1.2'
  } catch {
    return '0.1.2'
  }
}
