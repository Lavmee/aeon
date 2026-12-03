// What a call of a DeepSeek Harness tool is, as the timeline tells of calls: its kind with what a
// client needs of it, and what one line about it names it by. The names are the tools DSH 0.2.2
// declares (`dsh/docs/tool-catalog.md`); any other tool is `other`, with its arguments.

import type { PlanItem, Question, Subject, Tool } from './protocol.ts'

type Args = { [key: string]: unknown }

/** A call to `name` with `args`, the call's arguments as the model gave them. */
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
  const rest = without(args, ['sandbox_permissions', 'justification'])

  switch (name) {
    case 'bash':
    case 'pwsh': {
      return {
        name,
        subject: line(text('command')),
        kind: 'command',
        command: text('command') ?? '',
        ...(text('description') === undefined ? {} : { description: text('description') }),
        ...(args.run_in_background === true ? { background: true } : {}),
      }
    }
    case 'terminal_send':
      return { name, subject: line(text('input') ?? text('text')), kind: 'command', command: text('input') ?? text('text') ?? '' }
    case 'terminal_read':
      return { name, kind: 'task_control', action: 'output', target: 'command' }
    case 'terminal_signal':
    case 'terminal_close':
      return { name, kind: 'task_control', action: 'stop', target: 'command' }
    case 'job_output':
      return { name, kind: 'task_control', action: 'output', target: 'task' }
    case 'job_kill':
      return { name, kind: 'task_control', action: 'stop', target: 'task' }
    case 'read':
    case 'read_image':
    case 'office_render':
      return { name, subject: path('file_path') ?? path('path'), kind: 'read', ...argsOf(rest, ['file_path']) }
    case 'write':
      return { name, subject: path('file_path'), kind: 'write', content: text('content') ?? '' }
    case 'edit': {
      const old = typeof args.old_string === 'string' ? args.old_string : undefined
      const replacement = typeof args.new_string === 'string' ? args.new_string : undefined
      const edits = old === undefined || replacement === undefined ? undefined : [{ old, new: replacement }]
      return { name, subject: path('file_path'), kind: 'edit', ...(edits === undefined ? {} : { edits }) }
    }
    case 'apply_patch':
      return { name, kind: 'edit', ...argsOf(rest, []) }
    case 'glob':
    case 'grep':
      return { name, subject: line(text('pattern')), kind: 'search', ...argsOf(rest, ['pattern']) }
    case 'session_search':
    case 'session_event_search':
      return { name, subject: line(text('query')), kind: 'search', ...argsOf(rest, ['query']) }
    case 'web_fetch':
      return { name, subject: line(text('url')), kind: 'fetch' }
    case 'web_search': {
      const queries = Array.isArray(args.queries) ? args.queries.filter(q => typeof q === 'string') : []
      return { name, subject: line(queries.join(', ') || text('query')), kind: 'web_search' }
    }
    case 'subagent':
    case 'subagent_fork':
      return {
        name,
        kind: 'agent',
        ...(text('name') === undefined ? {} : { agent: text('name') }),
        ...(text('description') === undefined ? {} : { description: text('description') }),
        background: true,
      }
    case 'send_message':
      return { name, kind: 'message', ...argsOf(rest, []) }
    case 'todo_write':
      return { name, kind: 'todo', items: todos(args.todos) }
    case 'ask_user_question':
      return { name, kind: 'question', questions: questions(args.questions) }
    case 'exit_plan_mode':
      return { name, kind: 'plan', plan: text('plan') ?? '' }
    case 'skill':
      return { name, subject: line(text('name')), kind: 'skill' }
    case 'run_code':
      // The program's own calls come as calls of their own: this one says what it was for.
      return { name, subject: line(text('description')), kind: 'other', ...argsOf({ code: args.code }, []) }
  }
  const mcp = /^mcp__(.+?)__(.+)$/.exec(name)
  const shown = mcp ? `${mcp[1]} · ${mcp[2]}` : name
  return { name: shown, kind: 'other', ...argsOf(rest, []) }
}

/** The arguments a call's details show, less those its subject or kind already has. */
function argsOf(args: Args, shown: string[]): { args?: Args } {
  const left = without(args, shown)
  return Object.keys(left).length === 0 ? {} : { args: left }
}

function without(args: Args, keys: string[]): Args {
  const left: Args = {}
  for (const [key, value] of Object.entries(args)) {
    if (!keys.includes(key) && value !== undefined) left[key] = value
  }
  return left
}

/** The first line of a text with something on it. */
export function firstLine(text: string): string {
  return text.split('\n').find(l => l.trim() !== '') ?? ''
}

function todos(value: unknown): PlanItem[] {
  if (!Array.isArray(value)) return []
  return value.flatMap(item => {
    if (typeof item !== 'object' || item === null || typeof item.content !== 'string') return []
    const status = item.status === 'completed' ? 'done' : item.status === 'in_progress' ? 'in_progress' : 'pending'
    return [{ text: item.content, status }]
  })
}

function questions(value: unknown): Question[] {
  if (!Array.isArray(value)) return []
  return value.flatMap(item => {
    if (typeof item !== 'object' || item === null || typeof item.question !== 'string') return []
    const options = Array.isArray(item.options)
      ? item.options.flatMap((o: any) =>
          typeof o?.label === 'string'
            ? [{ label: o.label, ...(typeof o.description === 'string' ? { description: o.description } : {}) }]
            : [],
        )
      : []
    return [
      {
        question: item.question,
        ...(typeof item.header === 'string' ? { header: item.header } : {}),
        ...(options.length > 0 ? { options } : {}),
        ...(item.multi_select === true || item.multiSelect === true ? { multi_select: true } : {}),
      },
    ]
  })
}

/** A call's arguments as the model wrote them: JSON text, or already parsed. */
export function parseArgs(value: unknown): Args {
  if (typeof value === 'object' && value !== null && !Array.isArray(value)) return value as Args
  if (typeof value !== 'string') return {}
  try {
    const parsed: unknown = JSON.parse(value)
    return typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed) ? (parsed as Args) : {}
  } catch {
    return {}
  }
}
