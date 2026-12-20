// Antigravity's agent info, models and commands, as the apps' catalogs have them.

import type { AgentInfo, ModelOption, SlashCommand } from './protocol.ts'

export const AGENT = 'antigravity'
export const NAME = 'Antigravity'
/** Where the apps have room only for a few letters. */
export const SHORT = 'AGY'
export const BUNDLE_ID = 'com.google.antigravity'
export const ORCHESTRATOR: ModelOption = {
  value: 'gemini-pro-orchestrator-neon',
  display_name: 'Orchestrator (Neon)',
  description: 'Google',
}

const EFFORT_ORDER = ['low', 'medium', 'high', 'xhigh', 'max'] as const
const EFFORT_SUFFIX = /^(.+)-(low|medium|high|xhigh|max)$/
const DISPLAY_EFFORT = /\s*\((Low|Medium|High|XHigh|Max)\)\s*$/i

const GEMINI_WINDOW = 1_000_000
const CLAUDE_WINDOW = 200_000

/**
 * The agent as the apps list it. Antigravity's Desktop API doesn't expose permission modes per
 * session, so `modes` stays empty; sessions run in Antigravity's project workspaces.
 */
export function agentInfo(): AgentInfo {
  return { id: AGENT, name: NAME, short: SHORT, modes: [], workspaces: true }
}

/**
 * Parses `agy models` output (`<id>  <Display Name>`) into grouped `ModelOption` entries:
 * models differing only by trailing `-(low|medium|high|xhigh|max)` become one entry with
 * `effort_levels`, and the first entry is marked as the default fallback.
 */
export function parseModels(output: string): ModelOption[] {
  interface Group {
    base: string
    displayName: string
    provider: string
    efforts: { level: string; rawId: string }[]
    hasBare: boolean
  }

  const groups = new Map<string, Group>()
  for (const rawLine of output.split('\n')) {
    const line = rawLine.replace(/\r/g, '').trim()
    if (line === '') continue
    const match = /^([a-z0-9][a-z0-9._-]*)\s{2,}(.+)$/i.exec(line)
    if (!match) continue
    const rawId = match[1]!
    const rawLabel = match[2]!.trim()
    const split = splitModelId(rawId)
    const baseDisplay = rawLabel.replace(DISPLAY_EFFORT, '').trim() || split.model
    const provider = providerOf(split.model, baseDisplay)

    let group = groups.get(split.model)
    if (!group) {
      group = { base: split.model, displayName: baseDisplay, provider, efforts: [], hasBare: false }
      groups.set(split.model, group)
    }
    if (split.effort !== undefined) {
      if (!group.efforts.some(e => e.level === split.effort)) {
        group.efforts.push({ level: split.effort, rawId })
      }
    } else {
      group.hasBare = true
    }
  }

  if (groups.size === 0) return fallbackModels()

  const options: ModelOption[] = []
  for (const group of groups.values()) {
    const sorted = [...group.efforts].sort((a, b) => effortRank(a.level) - effortRank(b.level))
    const effortLevels = sorted.map(e => e.level)
    const defaultEffort = group.efforts[0]?.level
    const short = shortName(group.displayName)
    const isMore = !group.base.startsWith('gemini-')
    options.push({
      value: group.base,
      ...(isMore ? { more: true } : {}),
      display_name: group.displayName,
      ...(short === undefined ? {} : { short_name: short }),
      description: group.provider,
      ...(effortLevels.length > 0 ? { effort_levels: effortLevels } : {}),
      ...(defaultEffort === undefined ? {} : { default_effort: defaultEffort }),
    })
  }

  const first = options[0]
  if (first !== undefined) {
    const { is_default: _d, more: _m, ...rest } = first
    options.unshift({
      ...rest,
      value: 'default',
      is_default: true,
      display_name: 'Default',
      resolved_model: first.value,
    })
  }
  return options
}

/** Fallback models when `agy` CLI is unavailable. */
export function fallbackModels(): ModelOption[] {
  return [
    {
      value: 'pro',
      is_default: true,
      display_name: 'Pro',
      description: 'Google',
      resolved_model: 'pro',
    },
    {
      value: 'flash',
      display_name: 'Flash',
      description: 'Google',
    },
    {
      value: 'flash_lite',
      display_name: 'Flash Lite',
      description: 'Google',
    },
  ]
}

/** Splits an Antigravity model ID like `gemini-4-neon-high` into `{ model, effort }`. */
export function splitModelId(raw: string): { model: string; effort?: string } {
  const match = EFFORT_SUFFIX.exec(raw)
  if (!match) return { model: raw }
  return { model: match[1]!, effort: match[2]! }
}

/** The desktop records the picker's label in USER_SETTINGS_CHANGE, including the effort. */
export function selectedModelId(models: readonly ModelOption[], label: string): string | undefined {
  const effort = DISPLAY_EFFORT.exec(label)?.[1]?.toLowerCase()
  const name = label.replace(DISPLAY_EFFORT, '')
  const option = models.find(m => !m.is_default && m.display_name === name)
  if (!option) return name === ORCHESTRATOR.display_name ? ORCHESTRATOR.value : undefined
  if (effort && !option.effort_levels?.includes(effort)) return undefined
  return resolveModelId(models, option.value, effort)
}

/**
 * Resolves a `(model, effort)` choice from `ModelOption[]` back into a concrete Antigravity model
 * ID accepted by `agentapi --model=` and `CreateConversation`.
 */
export function resolveModelId(
  catalog: readonly ModelOption[],
  model: string | undefined,
  effort: string | undefined,
): string | undefined {
  if (model === undefined) return undefined
  const option =
    catalog.find(m => m.value === model && !m.is_default) ??
    catalog.find(m => m.value === model)
  if (!option) {
    return effort !== undefined ? `${model}-${effort}` : model
  }
  const base = option.resolved_model ?? option.value
  if (base === 'default') return undefined
  const levels = option.effort_levels ?? []
  if (levels.length === 0) return base
  const chosen = effort !== undefined && levels.includes(effort) ? effort : (option.default_effort ?? levels[0])
  return chosen !== undefined ? `${base}-${chosen}` : base
}

/** Context window size in tokens for an Antigravity model ID. */
export function windowForModel(model?: string): number {
  if (model && model.startsWith('claude-')) return CLAUDE_WINDOW
  return GEMINI_WINDOW
}

/** Built-in prompt slash commands Antigravity understands via `agentapi send-message`. */
export function defaultCommands(): SlashCommand[] {
  return [
    { name: 'compact', description: 'Summarize the conversation to free context window space' },
    { name: 'plan', description: 'Think through an implementation plan before editing' },
    { name: 'goal', description: 'Run thoroughly until the goal is achieved' },
    { name: 'grill-me', description: 'Interview to resolve design decisions before coding' },
    { name: 'boost', description: 'Deep reasoning and rigorous verification' },
    { name: 'browser', description: 'Use the browser agent for web tasks' },
    { name: 'schedule', description: 'Schedule a one-shot timer or recurring job' },
    { name: 'learn', description: 'Save a persistent convention or fix for future tasks' },
    { name: 'btw', description: 'Ask a quick side question' },
  ]
}

function effortRank(level: string): number {
  const idx = EFFORT_ORDER.indexOf(level as (typeof EFFORT_ORDER)[number])
  return idx >= 0 ? idx : EFFORT_ORDER.length
}

function providerOf(modelId: string, displayName: string): string {
  if (modelId.startsWith('claude-') || displayName.startsWith('Claude ')) return 'Anthropic'
  return 'Google'
}

function shortName(displayName: string): string | undefined {
  for (const prefix of ['Gemini ', 'Claude ']) {
    if (displayName.startsWith(prefix) && displayName.length > prefix.length) {
      return displayName.slice(prefix.length)
    }
  }
  return undefined
}
