// DeepSeek Harness's modes, models and commands, as the apps' catalogs have them.

import type { ModelCatalog, ModelSelection, PermissionPresets } from './dsh.ts'
import type { AgentInfo, AgentMode, ModelOption, SlashCommand } from './protocol.ts'

export const AGENT = 'dsh'
export const NAME = 'DeepSeek Harness'
/** Where the apps have room only for a few letters. */
export const SHORT = 'DSH'
export const BUNDLE_ID = 'com.deepseek.dsh'

/**
 * How much each permission preset does without asking. `auto` runs with full access but asks
 * when its reviewer model refuses a call, so it asks more than `danger-full-access`, which never
 * asks.
 */
const RANKS: { readonly [preset: string]: number } = {
  'read-only': 0,
  'workspace-write': 1,
  auto: 2,
  'danger-full-access': 3,
}

/**
 * The presets that are one of the apps' kinds. The sandboxed two ask about what leaves their
 * sandbox, which is neither "before edits" nor "before commands": the apps name them by DSH's own
 * words.
 */
const KINDS: { readonly [preset: string]: AgentMode['kind'] } = {
  auto: 'auto',
  'danger-full-access': 'bypass',
}

/**
 * The words DSH's window gives its built-in presets while the profile leaves their name as DSH
 * has it: their key, or these words.
 */
const LABELS: { readonly [preset: string]: string } = {
  'read-only': 'Read Only',
  'workspace-write': 'Workspace Write',
  'danger-full-access': 'Full access',
  auto: 'Auto review',
}

/** A preset's title as DSH's window shows it in English: a kebab-case name in title case. */
export function presetTitle(value: string, name: string): string {
  const label = LABELS[value]
  if (label !== undefined && (name === value || name === label)) return label
  if (!/^[a-z0-9]+(-[a-z0-9]+)*$/.test(name)) return name
  return name
    .split('-')
    .map(word => word.charAt(0).toUpperCase() + word.slice(1))
    .join(' ')
}

/**
 * The agent, with its permission presets in DSH's order and the one its settings start sessions
 * in. DSH lets a session go to any of them.
 */
export function agentInfo(presets: PermissionPresets): AgentInfo {
  const catalog = presets.catalog()
  const modes = catalog.options.map(
    (option): AgentMode => ({
      id: option.value,
      kind: KINDS[option.value] ?? 'other',
      title: presetTitle(option.value, option.name),
      ...(option.description ? { description: option.description } : {}),
      ...(RANKS[option.value] === undefined ? {} : { rank: RANKS[option.value] }),
      offered: true,
    }),
  )
  // DSH's sessions run in its registered workspaces, which its window calls so.
  return { id: AGENT, name: NAME, short: SHORT, modes, raises_open: true, workspaces: true, default_mode: catalog.defaultPreset }
}

/** A model as the apps' menus take it: its provider and its id. */
export function modelValue(selection: { provider: string; model: string }): string {
  return `${selection.provider}/${selection.model}`
}

/** The provider and model of a value of `modelValue`. */
export function parseModel(value: string): { provider: string; model: string } | undefined {
  const slash = value.indexOf('/')
  if (slash <= 0 || slash === value.length - 1) return undefined
  return { provider: value.slice(0, slash), model: value.slice(slash + 1) }
}

/**
 * The models of the catalog in DSH's order, after the default a session gets without one, which
 * stands for the model it is now. The first provider's models are those the desktop's picker shows
 * first; the others go under "More models".
 */
export function modelsOf(catalog: ModelCatalog): ModelOption[] {
  const options: ModelOption[] = []
  let fallback: ModelOption | undefined
  catalog.groups.forEach((group, place) => {
    for (const model of group.models) {
      const value = modelValue({ provider: group.id, model: model.id })
      const efforts = model.reasoning?.efforts.map(e => e.id) ?? []
      const short = shortName(model.name, group.name)
      const option: ModelOption = {
        value,
        display_name: model.name,
        ...(short === undefined ? {} : { short_name: short }),
        description: model.description ?? group.name,
        resolved_model: value,
        ...(efforts.length > 0 ? { effort_levels: efforts } : {}),
        ...(model.reasoning?.defaultEffort ? { default_effort: model.reasoning.defaultEffort } : {}),
      }
      if (value === modelValue(catalog.default)) fallback = option
      options.push(place > 0 ? { ...option, more: true } : option)
    }
  })
  if (fallback !== undefined) options.unshift({ ...fallback, is_default: true })
  return options
}

/**
 * A model's name without its maker's, which the provider's name begins with: `V4-Pro` for
 * `DeepSeek-V4-Pro` of the provider `DeepSeek` or `DeepSeek Account`. None for a name that doesn't
 * begin so, or is nothing else.
 */
export function shortName(model: string, provider: string): string | undefined {
  const dash = model.indexOf('-')
  if (dash <= 0 || dash === model.length - 1) return undefined
  return provider.split(/\s+/)[0] === model.slice(0, dash) ? model.slice(dash + 1) : undefined
}

/**
 * The selection a session moves to: `model` when given, with `effort` when given, else the effort
 * it had if the new model takes it, else the model's own default.
 */
export function selectionOf(
  catalog: ModelCatalog,
  current: ModelSelection | undefined,
  model: string | undefined,
  effort: string | undefined,
): ModelSelection {
  const route = model === undefined ? current : parseModel(model)
  if (route === undefined) throw new Error(model === undefined ? 'The session has no model yet' : `No model ${model}`)
  const listed = catalog.groups.find(g => g.id === route.provider)?.models.find(m => m.id === route.model)
  if (listed === undefined) throw new Error(`${NAME} doesn't offer ${route.model} now`)
  const efforts = listed.reasoning?.efforts.map(e => e.id) ?? []
  const wanted = effort ?? current?.reasoningEffort
  const chosen = wanted !== undefined && efforts.includes(wanted) ? wanted : undefined
  if (effort !== undefined && chosen === undefined) throw new Error(`${listed.name} takes no effort ${effort}`)
  return { provider: route.provider, model: route.model, ...(chosen === undefined ? {} : { reasoningEffort: chosen }) }
}

/** The slash commands of a session. */
export function commandsOf(list: readonly { name: string; description: string; input?: { hint: string } }[]): SlashCommand[] {
  return list.map(command => ({
    name: command.name,
    description: command.description,
    ...(command.input?.hint ? { argument_hint: command.input.hint } : {}),
  }))
}
