// Antigravity tool calls mapped onto Aeon's timeline `Tool` descriptors.

import type { PlanItem, Question, Subject, Tool } from './protocol.ts'

export type Args = { [key: string]: unknown }

/**
 * Antigravity writes each property inside `transcript.jsonl`'s `tool_calls[i].args` as a
 * JSON-encoded string (for example, `"\"/path\""` or `"200"`). This unwraps each string field back
 * into its structured value while falling back to the raw string when a value isn't valid JSON.
 */
export function decodeArgs(raw: unknown): Args {
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return {}
  const decoded: Args = {}
  for (const [key, value] of Object.entries(raw as Args)) {
    if (typeof value === 'string') {
      try {
        decoded[key] = JSON.parse(value)
      } catch {
        decoded[key] = value
      }
    } else if (value !== undefined) {
      decoded[key] = value
    }
  }
  return decoded
}

/** Converts an Antigravity tool name and decoded arguments into an Aeon `Tool`. */
export function toolOf(name: string, args: Args): Tool {
  const text = (key: string): string | undefined => {
    const value = args[key]
    return typeof value === 'string' && value !== '' ? value : undefined
  }
  const path = (key: string): Subject | undefined => {
    const value = text(key)
    return value === undefined ? undefined : { path: value }
  }
  const line = (value: string | undefined): Subject | undefined =>
    value === undefined || firstLine(value) === '' ? undefined : { text: firstLine(value) }

  switch (name) {
    case 'run_command': {
      const command = text('CommandLine') ?? ''
      const description = text('toolSummary')
      return {
        name,
        subject: line(command),
        kind: 'command',
        command,
        ...(description === undefined ? {} : { description }),
        ...(args.IsDaemon === true ? { background: true } : {}),
      }
    }
    case 'read_file':
      return { name, subject: path('Path'), kind: 'read', ...argsOf(args, ['Path']) }
    case 'write_file':
      return { name, subject: path('Path'), kind: 'write', content: text('Content') ?? '' }
    case 'edit_file': {
      const edits = editsOf(args)
      return { name, subject: path('Path'), kind: 'edit', ...(edits === undefined ? {} : { edits }) }
    }
    case 'search_web':
      return { name, subject: line(text('query')), kind: 'web_search', ...argsOf(args, ['query']) }
    case 'update_steps':
      return { name, kind: 'todo', items: todos(args.steps) }
    case 'ask_question':
      return { name, kind: 'question', questions: questions(args.questions) }
    case 'exit_plan_mode':
      return { name, kind: 'plan', plan: text('plan') ?? '' }
    case 'invoke_subagent':
      return {
        name,
        kind: 'agent',
        ...(text('Role') ?? text('TypeName') ? { agent: text('Role') ?? text('TypeName') } : {}),
        ...(firstLine(text('Prompt') ?? '') !== '' ? { description: firstLine(text('Prompt') ?? '') } : {}),
        background: true,
      }
    case 'send_message':
      return { name, kind: 'message', ...argsOf(args, []) }
    case 'manage_task':
      return {
        name,
        kind: 'task_control',
        action: text('Action') === 'kill' ? 'stop' : 'output',
        target: 'task',
      }
    case 'update_focus':
      return { name, subject: line(text('focus')), kind: 'internal' }
    case 'search_marketplace':
    case 'list_resources':
    case 'read_resource':
      return { name, kind: 'search', ...argsOf(args, []) }
  }

  const mcp = /^mcp_([^_]+(?:-[^_]+)*)_(.+)$/.exec(name)
  if (mcp) {
    return { name: `${mcp[1]} · ${mcp[2]}`, kind: 'other', ...argsOf(args, []) }
  }
  return { name, kind: 'other', ...argsOf(args, []) }
}

/** First non-empty line of text, for compact subjects in the timeline. */
export function firstLine(text: string): string {
  return text.split('\n').find(l => l.trim() !== '') ?? ''
}

function editsOf(args: Args): { old: string; new: string }[] | undefined {
  if (typeof args.Target === 'string' && typeof args.Replacement === 'string') {
    return [{ old: args.Target, new: args.Replacement }]
  }
  if (Array.isArray(args.Edits)) {
    const out: { old: string; new: string }[] = []
    for (const item of args.Edits) {
      if (
        typeof item === 'object' &&
        item !== null &&
        typeof (item as Args).Target === 'string' &&
        typeof (item as Args).Replacement === 'string'
      ) {
        out.push({ old: (item as Args).Target as string, new: (item as Args).Replacement as string })
      }
    }
    if (out.length > 0) return out
  }
  return undefined
}

function todos(value: unknown): PlanItem[] {
  if (!Array.isArray(value)) return []
  return value.flatMap(item => {
    if (typeof item !== 'object' || item === null) return []
    const row = item as Args
    if (typeof row.title !== 'string') return []
    const status = row.status === 'done' ? 'done' : row.status === 'in_progress' ? 'in_progress' : 'pending'
    return [{ text: row.title, status }]
  })
}

function questions(value: unknown): Question[] {
  if (!Array.isArray(value)) return []
  return value.flatMap(item => {
    if (typeof item !== 'object' || item === null) return []
    const q = item as Args
    if (typeof q.question !== 'string') return []
    const options = Array.isArray(q.options)
      ? q.options.flatMap((opt): { label: string; description?: string }[] => {
          if (typeof opt === 'string') return [{ label: opt }]
          if (typeof opt === 'object' && opt !== null && typeof (opt as Args).label === 'string') {
            const o = opt as Args
            return [{ label: o.label as string, ...(typeof o.description === 'string' ? { description: o.description } : {}) }]
          }
          return []
        })
      : []
    return [
      {
        question: q.question,
        ...(typeof q.header === 'string' ? { header: q.header } : {}),
        ...(options.length > 0 ? { options } : {}),
        ...(q.is_multi_select === true || q.multi_select === true ? { multi_select: true } : {}),
      },
    ]
  })
}

function argsOf(args: Args, shown: string[]): { args?: Args } {
  const left: Args = {}
  for (const [key, value] of Object.entries(args)) {
    if (!shown.includes(key) && value !== undefined) left[key] = value
  }
  return Object.keys(left).length === 0 ? {} : { args: left }
}
