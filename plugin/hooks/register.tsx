import type { ContextCategory, EngineInterface, ModelEffort, PermissionRequestDecision, Register } from 'claude-code'
import { atom, read, update } from 'claude-code'
import type { Override } from '../types'

// Talks to aeond, the Aeon daemon, over bridge.sock in its home
// (HTTP over a Unix socket; the protocol is in the daemon's desktop.rs).
// Every call fails quietly when the daemon is not running: the session then
// behaves exactly as without this mod.
//
// An engine refuses a module that hooks an event it doesn't have, so the module hooks only events
// that Claude Code 2.1.331 has too; what later engines added it calls, and an older engine's
// refusal leaves things as before. It type-checks against the types of either.

/** How long the daemon may hold a poll before answering that nothing happened. */
const POLL_WAIT_MS = 25_000
/** A poll that takes longer than its wait and this is a daemon that hung: give up on it. */
const POLL_GRACE_MS = 10_000
/** Polls that come back sooner wait the rest of this: an older daemon answers at once. */
const MIN_POLL_MS = 1000
/** While the daemon is away, polls come further apart, up to this. */
const MAX_BACKOFF_MS = 30_000
/** Any other request that takes longer has a daemon that hung. */
const REQUEST_TIMEOUT_MS = 5000
/**
 * How long a permission may wait for a phone. The daemon hands it back to the Mac sooner: after
 * three minutes while someone uses the Mac, or once they are back; while nobody does, it waits
 * up to this for an answer from a push notification.
 */
const PERMISSION_TIMEOUT_MS = 61 * 60_000
/** What the daemon is told it may wait, short of the mod giving up. */
const PERMISSION_WAIT_MS = PERMISSION_TIMEOUT_MS - 60_000
/**
 * How long one request for a permission waits for the phone before the daemon answers that it
 * still waits and the mod asks again: Claude Code ends a mod's request after half a minute.
 */
const PERMISSION_HOLD_MS = 20_000
/** A report must never hold the session up. */
const REPORT_BUDGET_MS = 300
/** How often the mod looks at what the session waits on while a turn runs. */
const STATE_EVERY_MS = 1500
/** After the session ends, when the mod looks for the conversation /clear or a resume put in. */
const FOLLOW_MS = 1000
/** The first engine that puts a prompt into the turn under way (`wait: false`). */
const STEERS_FROM = [2, 1, 333]

type Command =
  /** `now`: into the turn under way, rather than after it. */
  | { kind: 'message'; id: string; text: string; now?: boolean }
  | { kind: 'interrupt'; id: string }
  | { kind: 'compact'; id: string }
  | { kind: 'mode'; id: string; mode: string }
  | { kind: 'override'; id: string; model?: string | null; effort?: string | null; title?: string | null }
  /** `target`: the desktop app's id of a session (`local_…`), or `self` for this one. */
  | { kind: 'pin'; id: string; target: string; pinned: boolean }

type PollAnswer = { commands?: Command[]; watched?: boolean }

type Allow = Extract<PermissionRequestDecision, { behavior: 'allow' }>

type PermissionAnswer = {
  decision?: 'allow' | 'deny' | 'ask'
  message?: string | null
  /** The phone's answers to Claude's questions: the tool's input with `answers`. */
  updated_input?: Allow['updatedInput'] | null
  /** The mode a plan goes on in: `setMode` after ExitPlanMode. */
  updated_permissions?: Allow['updatedPermissions'] | null
  /** No answer yet: the daemon keeps the request under this id, to be asked for again. */
  pending?: string
}

/** The socket, once this session takes part; undefined keeps the mod out of the way. */
let socket: string | undefined
let sessionId = ''
let cwd = ''
let surface: string | null = null
let busy = false
let turnId: string | undefined
/** A phone has this session open, so a permission may be answered there. */
let isWatched = false
/** The last call the engine decided to ask about, to tie a permission to its tool call. */
let lastAsk: { tool: string; toolUseId: string } | undefined
/** Where the daemon keeps files a phone sent, with the trailing slash. */
let uploads: string | undefined
/** Polls in a row the daemon didn't answer. */
let failures = 0
/** The slash commands as the daemon last heard them, to tell it only of a change. */
let reportedCommands: string | undefined
/** The mode, model and effort as the daemon last heard them, to tell it only of a change. */
let reportedSettings: string | undefined
/** The engine puts a phone's message into the turn under way. */
let steers = false
/** A person is at the session's prompt: false for a `-p` run or the SDK, as the desktop app runs its sessions. */
let interactive = true
/** What the session waits on at the Mac (a dialog, a permission), as the engine said last. */
let waitingFor: string | undefined
/** The mod looks at what the session waits on, while a turn runs. */
let watchingState = false
/** Polls of an earlier generation stop: a session swapped in starts polling anew. */
let pollGeneration = 0
/** Claude's questions also put to the phones, by call: their card on the Mac says so. */
const besidePhones = new Set<string>()

/**
 * What a phone put over the Mac's model and effort for this session's requests. The desktop app
 * lets no session change its own model or effort (`set_session_model` refuses "self"), so the mod
 * changes them in each request instead, and says so over the prompt there: the app's menu goes on
 * showing its own. In the session's state, kept with the conversation, so a reload of the mod and
 * a resumed session keep it; an engine older than that loses it with the process.
 */
const OVERRIDE = { plugin: 'aeon', key: 'override' } as const
const overridden = atom(OVERRIDE, null)

/** The desktop app's own tools, which every session of it has: its menus, as calls. */
const DESKTOP_TOOLS = 'ccd_session_mgmt'
/** The desktop app's tools for its sidebar: groups, pins. */
const SIDEBAR_TOOLS = 'ccd_sidebar'

async function call<T>(
  $: EngineInterface,
  path: string,
  body: Record<string, unknown>,
  timeoutMs = REQUEST_TIMEOUT_MS,
): Promise<T> {
  if (socket === undefined) {
    throw new Error('not active')
  }
  const fetched = $.http.fetch(`http://aeond${path}`, {
    method: 'POST',
    socketPath: socket,
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  })
  // A daemon that accepts and never answers must not hold anything up for good.
  const timedOut = $.clock.sleep(timeoutMs).then((): never => {
    throw new Error('aeond did not answer')
  })
  const response = await Promise.race([fetched, timedOut])
  if (!response.ok) {
    throw new Error(`aeond answered ${response.status}`)
  }
  return JSON.parse(response.text) as T
}

/** Tells the daemon what happened, without waiting long for it. */
async function report($: EngineInterface, kind: string): Promise<void> {
  if (socket === undefined || sessionId === '') {
    return
  }
  const sent = call($, '/v1/event', { session: sessionId, kind }).catch(() => undefined)
  await Promise.race([sent, $.clock.sleep(REPORT_BUDGET_MS)])
}

/**
 * Asks the daemon for what a phone wants of this session. The daemon holds the poll until there
 * is something (a message, a stop, a phone opening or leaving the session) or `POLL_WAIT_MS`
 * passed, and the next poll follows at once: commands arrive the moment they are sent, and an
 * idle session asks a couple of times a minute. While the daemon is away, polls back off.
 */
async function poll($: EngineInterface, generation = pollGeneration): Promise<void> {
  let wait = 0
  try {
    const id = await $.session.id()
    if (id !== sessionId) {
      // /clear or a resume moved this process to another session.
      void report($, 'end')
      sessionId = id
    }
    const started = await $.clock.now()
    const answer = await call<PollAnswer>(
      $,
      '/v1/poll',
      // `compacts`: this mod takes `compact` (`$.session.compact()`); the first ones took it for a
      // stop. `pins`: it takes `pin`, which only the desktop app's tools can do. `steers`: it puts
      // a message marked `now` into the turn under way.
      {
        session: sessionId,
        cwd,
        surface,
        busy,
        watched: isWatched,
        wait_ms: POLL_WAIT_MS,
        compacts: true,
        pins: surface === 'desktop',
        steers,
        waiting_for: waitingFor,
      },
      POLL_WAIT_MS + POLL_GRACE_MS,
    )
    if (generation !== pollGeneration) {
      // The session was swapped meanwhile, and its own polls ask for it now.
      return
    }
    failures = 0
    isWatched = answer.watched === true
    // While a phone has it open, what the Mac's menus changed reaches it within a poll; a daemon
    // that came back (nothing reported since it went) hears it at once.
    if (isWatched || reportedSettings === undefined) {
      void reportSettings($)
    }
    const commands = answer.commands ?? []
    for (const command of commands) {
      if (command.kind === 'message') {
        $.ui.toast(say('message'))
        // Not awaited: it resolves only once the turn starts, and polling must go on.
        void submit($, command.text, command.now === true)
      } else if (command.kind === 'compact') {
        // Not awaited either: a compaction takes a minute.
        void compact($)
      } else if (command.kind === 'mode') {
        void setMode($, command.mode)
      } else if (command.kind === 'override') {
        void setOverride($, { model: command.model ?? undefined, effort: command.effort ?? undefined, title: command.title ?? undefined })
      } else if (command.kind === 'pin') {
        void pin($, command.id, command.target, command.pinned)
      } else if (command.kind === 'interrupt' && turnId !== undefined) {
        // Only a stop stops: a kind a later daemon has is not one.
        await $.turn.abort({ turnId }).catch(() => undefined)
      }
    }
    if (commands.length === 0) {
      wait = Math.max(0, MIN_POLL_MS - ((await $.clock.now()) - started))
    }
  } catch {
    isWatched = false
    // A daemon that restarted knows nothing of them.
    reportedSettings = undefined
    failures += 1
    wait = Math.min(MAX_BACKOFF_MS, MIN_POLL_MS * 2 ** Math.min(failures - 1, 5))
  }
  if (generation !== pollGeneration) {
    return
  }
  $.clock.after(Math.max(1, wait), () => {
    if (generation === pollGeneration) {
      void poll($, generation)
    }
  })
}

/**
 * Submits a phone's message as if typed here: `/name args` runs that slash command, as the prompt
 * box would, when the session has one of that name; anything else is a prompt, which with `now`
 * enters the turn under way, after the tool calls running.
 */
async function submit($: EngineInterface, text: string, now = false): Promise<void> {
  const slash = /^\/([^\s/]+)(?:\s+([\s\S]*))?$/.exec(text.trim())
  if (slash !== null) {
    const [, name = '', args = ''] = slash
    // Compaction has a call of its own, the one the phone's button makes: run as a command from
    // here, `/compact` did nothing at all.
    if (name === 'compact') {
      void compact($, args.trim() || undefined)
      return
    }
    const commands = await $.command.list().catch(() => [])
    if (commands.some(c => c.name === name)) {
      $.ui.toast(say('command', { name }))
      await $.command.run({ command: name, args }).catch((e: unknown) => {
        // Said here at least, rather than lost.
        const why = e instanceof Error ? e.message : String(e)
        $.ui.toast(say('command_failed', { name, why }))
      })
      return
    }
  }
  if (now) {
    // Refused, it goes after the turn, as without `now`.
    const intoTurn = { text, asUser: true as const, wait: false }
    if (await $.prompt.submit(intoTurn).then(() => true, () => false)) {
      return
    }
  }
  await $.prompt.submit({ text, asUser: true }).catch(() => undefined)
}

/**
 * Tells the daemon the slash commands this session has, for the phone's composer, when they
 * changed since it last heard: a plugin or a skill came or went. Not awaited by anyone.
 */
async function reportCommands($: EngineInterface): Promise<void> {
  if (socket === undefined || sessionId === '') {
    return
  }
  try {
    const commands = (await $.command.list()).map(c => ({ name: c.name, description: c.description, builtin: c.source === 'builtin' }))
    const json = JSON.stringify(commands)
    if (json === reportedCommands) {
      return
    }
    await call($, '/v1/commands', { session: sessionId, cwd, commands })
    reportedCommands = json
  } catch {
    // The phone goes on with the list it has.
  }
}

/** The subscription's limit windows as the session read them, in the daemon's words. */
type Window = { kind: string; percentUsed: number; resetsAt?: string }

/**
 * Tells the daemon the subscription's limits, which come with Claude's requests: phones show them.
 * Not awaited by anyone.
 */
async function reportLimits($: EngineInterface, windows: readonly Window[]): Promise<void> {
  if (socket === undefined || windows.length === 0) {
    return
  }
  const body = windows.map(w => {
    const resets = w.resetsAt === undefined ? NaN : Date.parse(w.resetsAt)
    return { kind: w.kind, used_percent: w.percentUsed, resets_at_ms: Number.isNaN(resets) ? undefined : resets }
  })
  await call($, '/v1/limits', { windows: body }).catch(() => undefined)
}

/**
 * Tells the daemon how full the context window is, and what fills it, for the phone's session
 * panel: the window is what a phone can't read from the transcript. The breakdown is the local
 * estimate, which asks the API nothing. Not awaited by anyone.
 */
async function reportContext($: EngineInterface): Promise<void> {
  if (socket === undefined || sessionId === '') {
    return
  }
  try {
    const { context } = await $.session.usage({ breakdown: 'summary' })
    const breakdown = context.breakdown
    const parts = breakdown === undefined ? undefined : contextParts(breakdown.categories)
    // Where Claude compacts by itself; an engine that doesn't say leaves it out.
    const compactAt = breakdown?.isAutoCompactEnabled === true ? breakdown.autoCompactThreshold : undefined
    await call($, '/v1/context', { session: sessionId, tokens: context.tokens, window: context.window, parts, compact_at: compactAt })
  } catch {
    // The panel goes on with what the transcript says.
  }
}

/**
 * The breakdown's rows in the three a phone shows: the system prompt with the memory files, the
 * tool definitions (the engine's, MCP servers', agents and skills listed), and the conversation.
 * Free space, the compaction buffer and tools loaded on demand are not in use.
 */
function contextParts(categories: readonly ContextCategory[]): { system: number; tools: number; messages: number } {
  const parts = { system: 0, tools: 0, messages: 0 }
  for (const category of categories) {
    if (category.kind !== 'used') {
      continue
    }
    // The kinds don't say which rows are which, so the names /context prints do.
    const name = category.name.toLowerCase()
    const part = name.includes('message') ? 'messages' : name.includes('system prompt') || name.includes('memory') ? 'system' : 'tools'
    parts[part] += Math.max(0, Math.round(category.tokens))
  }
  return parts
}

type Settings = {
  mode?: string
  model?: string
  effort?: string
  override_model?: string
  override_effort?: string
  /** The mode can be lowered from a phone: the desktop app's tools are there. */
  sets_mode: boolean
}

/**
 * The session's mode, model and effort as its menus show them, and what a phone put over them.
 * The desktop app tells them (`get_session` of "self"); a terminal has no such tools, and there
 * the engine tells the model and, from 2.1.333, the mode. The engine's mode is the one the
 * session works in, which the desktop's menu follows.
 */
async function readSettings($: EngineInterface): Promise<Settings> {
  const settings: Settings = { sets_mode: false }
  if (surface === 'desktop') {
    try {
      const result = await $.mcp.call(DESKTOP_TOOLS, 'get_session', { session_id: 'self' })
      const text = result.content.find(block => block.type === 'text')?.text
      if (!result.isError && text !== undefined) {
        const session = JSON.parse(text) as { model?: unknown; effort?: unknown; permissionMode?: unknown }
        const word = (value: unknown) => (typeof value === 'string' && value !== '' ? value : undefined)
        settings.model = word(session.model)
        settings.effort = word(session.effort)
        settings.mode = word(session.permissionMode)
        settings.sets_mode = settings.mode !== undefined
      }
    } catch {
      // As in a terminal, then.
    }
  }
  settings.model ??= await $.session.model().catch(() => undefined)
  const mode: unknown = await $.state.get({ plugin: 'engine', key: 'mode' } as never).catch(() => undefined)
  if (typeof mode === 'string' && mode !== '') {
    settings.mode = mode
  }
  const override = await read($, overridden)
  if (override !== null) {
    settings.override_model = override.model
    settings.override_effort = override.effort
  }
  return settings
}

/** Tells the daemon the session's settings, when they changed since it last heard. Not awaited by anyone. */
async function reportSettings($: EngineInterface): Promise<void> {
  if (socket === undefined || sessionId === '') {
    return
  }
  try {
    const settings = await readSettings($)
    const json = JSON.stringify(settings)
    if (json === reportedSettings) {
      return
    }
    // A daemon that doesn't know the session yet (this came before the first poll) hears it again.
    const { known } = await call<{ known?: boolean }>($, '/v1/settings', { session: sessionId, ...settings })
    if (known !== false) {
      reportedSettings = json
    }
  } catch {
    // Told on the next poll.
  }
}

/**
 * Moves the mod to the conversation /clear or a resume put in this process, if they did: the
 * daemon hears of it now, rather than after the poll under way. Both end the session
 * (`session.end`) and go on in the same process; `session.load`, which tells the new id, would
 * keep the module from loading on Claude Code before 2.1.333.
 */
async function follow($: EngineInterface): Promise<void> {
  const id = await $.session.id().catch(() => sessionId)
  if (socket === undefined || id === sessionId) {
    return
  }
  sessionId = id
  reportedSettings = undefined
  pollGeneration += 1
  void poll($, pollGeneration)
  void reportContext($)
  $.clock.after(1000, () => {
    void reportSettings($)
  })
}

/**
 * Tells the phones what the session waits on at the Mac (a permission, a dialog), looking while a
 * turn runs. The engine says it from 2.1.333 (`state` of `$.session.info()`), and nothing before;
 * its `session.state` event would keep the module from loading on an older one.
 */
async function watchState($: EngineInterface): Promise<void> {
  const info = (await $.session.info().catch(() => undefined)) as { state?: { status?: string; waitingFor?: string } } | undefined
  const now = info?.state?.status === 'waiting' ? info.state.waitingFor : undefined
  if (now !== waitingFor && sessionId !== '') {
    waitingFor = now
    void call($, '/v1/event', { session: sessionId, kind: 'state', waiting_for: now ?? null }).catch(() => undefined)
  }
  if (busy) {
    $.clock.after(STATE_EVERY_MS, () => {
      void watchState($)
    })
  } else {
    watchingState = false
  }
}

/** The engine is that version or later, by its `major.minor.patch`. */
function engineFrom(version: string, from: readonly number[]): boolean {
  const parts = version.split(/[.-]/).slice(0, from.length).map(Number)
  for (const [i, least] of from.entries()) {
    const part = parts[i] ?? 0
    if (part !== least) {
      return part > least
    }
  }
  return true
}

/**
 * The language the mod speaks on the Mac's screen: the session's locale, as a terminal or the
 * desktop app passes it on, if the app speaks it; English otherwise. Read once, as the session starts.
 */
let lang: Lang = 'en'

/** The language of a locale such as `de_DE.UTF-8`, `zh_TW` or `pt_PT`, as the app names it. */
function langOf(locale: string): Lang {
  const parts = (locale.split('.')[0] ?? '').replace('_', '-').toLowerCase().split('-')
  const language = parts[0] ?? ''
  if (language === 'zh') {
    return parts.some((part) => ['hant', 'tw', 'hk', 'mo'].includes(part)) ? 'zh-Hant' : 'zh-Hans'
  }
  if (language === 'pt') {
    return 'pt-BR'
  }
  return (LANGS as readonly string[]).includes(language) ? (language as Lang) : 'en'
}

/**
 * What the mod says on the Mac's screen, in its language, with `values` in place of `{name}`.
 * What it says to Claude is English.
 */
function say(phrase: Phrase, values: Record<string, string> = {}): string {
  return WORDS[phrase][lang].replace(/\{(\w+)\}/g, (_, name: string) => values[name] ?? '')
}

/** Tells the daemon, for the phone, why what it asked for did not happen. */
async function refuse($: EngineInterface, error: string): Promise<void> {
  await call($, '/v1/event', { session: sessionId, kind: 'refused', error }).catch(() => undefined)
}

/** The modes as the phone names them. */
const MODE_TITLES: Record<string, Phrase> = {
  default: 'mode_default',
  acceptEdits: 'mode_acceptEdits',
  plan: 'mode_plan',
  auto: 'mode_auto',
  bypassPermissions: 'mode_bypassPermissions',
}

/**
 * Puts the session in the mode a phone picked, through the desktop app's own switch, so its menu
 * shows it: a lower mode goes at once; a higher one the app puts to the person here, and the call
 * waits for them.
 */
async function setMode($: EngineInterface, mode: string): Promise<void> {
  let error: string | undefined
  try {
    const result = await $.mcp.call(DESKTOP_TOOLS, 'set_session_permission_mode', { session_id: 'self', mode })
    if (result.isError) {
      error = result.content.map(block => block.text ?? '').join(' ').trim() || 'the desktop app refused'
    }
  } catch (e) {
    error = e instanceof Error ? e.message : String(e)
  }
  if (error === undefined) {
    const phrase = MODE_TITLES[mode]
    $.ui.toast(say('mode', { mode: phrase ? say(phrase) : mode }))
  } else {
    $.ui.toast(say('mode_failed', { error }))
    await refuse($, error)
  }
  await reportSettings($)
}

/** Puts a phone's model and effort over the Mac's, or takes them off (neither given). */
async function setOverride($: EngineInterface, override: Override): Promise<void> {
  const value = override.model === undefined && override.effort === undefined ? null : override
  // An engine that keeps nothing with the conversation keeps it for the process.
  await $.state.set(OVERRIDE, value, { lasts: 'transcript' } as never).catch(() => update($, overridden, () => value))
  const picked = value === null ? '' : (value.title ?? value.model ?? value.effort)
  $.ui.toast(value === null
    ? say('model_back')
    : say('model_picked', { picked: String(picked ?? '') }))
  await reportSettings($)
}

/**
 * Compacts the conversation for a phone, as `/compact` would, with what the summary should keep
 * when it was typed after `/compact`, and tells the daemon how it went.
 */
async function compact($: EngineInterface, instructions?: string): Promise<void> {
  $.ui.toast(say('compacting'))
  // A session nobody is at the prompt of has no call for it: it compacts in a turn of its own, as
  // the command `/compact` typed, which its engine says when it refuses the call.
  const asCommand = () =>
    $.command.run({ command: 'compact', args: instructions }).then(
      () => undefined,
      (failed: unknown) => (failed instanceof Error ? failed.message : String(failed)),
    )
  let error: string | undefined
  if (!interactive) {
    error = await asCommand()
  } else {
    try {
      const result = await $.session.compact(instructions === undefined ? undefined : { instructions })
      error = result.skip
    } catch (e) {
      error = e instanceof Error ? e.message : String(e)
      // A mod loaded after its session started didn't hear whether anyone is at the prompt.
      if (/headless/i.test(error)) {
        error = await asCommand()
      }
    }
  }
  await call($, '/v1/event', { session: sessionId, kind: 'compacted', error }).catch(() => undefined)
  void reportContext($)
}

/**
 * Pins a session in the desktop app's sidebar, or unpins it, for a phone: this one, or any other
 * of the app's, which the phone can't reach itself. Tells the daemon how it went.
 */
async function pin($: EngineInterface, id: string, target: string, pinned: boolean): Promise<void> {
  let error: string | undefined
  try {
    const result = await $.mcp.call(SIDEBAR_TOOLS, 'set_pinned', { session_id: target, pinned })
    if (result.isError) {
      error = result.content.map(block => block.text ?? '').join(' ').trim() || 'the desktop app refused'
    }
  } catch (e) {
    error = e instanceof Error ? e.message : String(e)
  }
  await call($, '/v1/event', { session: sessionId, kind: 'pinned', id, error }).catch(() => undefined)
}

/** Joins the daemon's list once this session is one a person works in. */
/** The daemon's home where it keeps it by default: Rust's config folder, which differs by system. */
async function daemonHome($: EngineInterface): Promise<string> {
  const home = (await $.env.get('HOME')) ?? ''
  const { platform } = await $.session.info()
  if (platform === undefined || platform === 'macos') {
    return `${home}/Library/Application Support/aeond`
  }
  return `${(await $.env.get('XDG_CONFIG_HOME')) ?? `${home}/.config`}/aeond`
}

async function activate($: EngineInterface): Promise<void> {
  if (socket !== undefined) {
    return
  }
  // Runs the daemon starts itself are driven from the phone already.
  if ((await $.env.get('AEON_DAEMON_RUN')) === '1') {
    return
  }
  const surfaces = await $.session.surfaces()
  if (surfaces.length === 0) {
    return
  }
  const locale = (await $.env.get('LC_ALL')) || (await $.env.get('LC_MESSAGES')) || (await $.env.get('LANG')) || ''
  lang = langOf(locale)
  const home = (await $.env.get('AEON_HOME')) ?? (await daemonHome($))
  socket = `${home}/bridge.sock`
  uploads = `${home}/uploads/`
  surface = surfaces[0] ?? null
  cwd = await $.session.cwd()
  sessionId = await $.session.id()
  steers = engineFrom((await $.session.version().catch(() => undefined))?.version ?? '', STEERS_FROM)
  void poll($)
  void $.session
    .usage()
    .then(usage => reportLimits($, usage.rateLimits))
    .catch(() => undefined)
  void reportContext($)
  void reportCommands($)
  // Once the first poll is in, so the daemon knows the session.
  $.clock.after(1000, () => {
    void reportSettings($)
  })
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    interactive = e.isInteractive
    await activate($)
    return started
  })

  // A surface that attaches later (a desktop window opening the session).
  on('session.attach', async ($, e, next) => {
    const attached = await next(e)
    await activate($)
    return attached
  })

  // A limit window moved a whole point, or the account's limit status changed; after a turn,
  // the context's fill moved.
  on('session.measure', async ($, e, next) => {
    if (e.changed.includes('rateLimits')) {
      void reportLimits($, e.rateLimits)
    }
    if (e.changed.includes('context')) {
      void reportContext($)
    }
    return next(e)
  })

  // The process ends with it, or goes on in the conversation /clear or a resume put in.
  on('session.end', async ($, e, next) => {
    await report($, 'end')
    const ended = await next(e)
    $.clock.after(FOLLOW_MS, () => {
      void follow($)
    })
    return ended
  })

  // The mode changed, in the menu here, by Shift+Tab or by an answer: a phone sees it at once.
  on('state.set', { plugin: 'engine', key: 'mode' } as never, async ($, e, next) => {
    const set = await next(e)
    void reportSettings($)
    return set
  })

  // A compaction of the conversation (`/compact`, the threshold, a phone's button) takes a minute
  // or two in which no step shows: the phone says so meanwhile. A subagent's own, and one computed
  // ahead of time, keep nobody waiting.
  on('session.compact', async ($, e, next) => {
    if (e.agentId !== undefined || e.trigger === 'precompute') {
      return next(e)
    }
    // Not awaited: the compaction starts at once. Its end goes once the daemon has its start (or
    // never will), so a short one can't end before it began.
    const started = call($, '/v1/event', { session: sessionId, kind: 'compact_start' }).catch(() => undefined)
    try {
      return await next(e)
    } finally {
      void started.then(() => report($, 'compact_end'))
    }
  })

  on('turn.start', async ($, e, next) => {
    const started = await next(e)
    if (e.agentId === undefined) {
      busy = true
      turnId = e.turnId
      // Not awaited: the turn goes on whatever the daemon is doing.
      void report($, 'turn_start')
      if (!watchingState && socket !== undefined) {
        watchingState = true
        void watchState($)
      }
    }
    return started
  })

  on('turn.complete', async ($, e, next) => {
    const completed = await next(e)
    if (e.agentId === undefined) {
      busy = false
      turnId = undefined
      void report($, 'turn_complete')
      void reportCommands($)
      void reportSettings($)
    }
    return completed
  })

  // The model and effort a phone put over the Mac's, on each request of the main loop; a
  // subagent's are its own.
  on('turn.step', async function* ($, e, next) {
    const override = e.agentId === undefined ? await read($, overridden) : null
    if (override === null) {
      return yield* next(e)
    }
    return yield* next({ ...e, model: override.model ?? e.model, effort: (override.effort as ModelEffort | undefined) ?? e.effort })
  })

  // Over the prompt, while a phone's model or effort stands in for the menu's: what it is, and a
  // way back to the menu's.
  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const override = await read($, overridden)
    if (override === null || e.props.hasSurvey) {
      return next(e)
    }
    const { Box, Text, Button } = $.ui.resolve(e)
    const title = override.title ?? [override.model, override.effort].filter(Boolean).join(' · ')
    return (
      <Box flexDirection="row" alignItems="center" gap={1}>
        <Text dimColor>{say('from_phone')}{title}</Text>
        <Button key="aeon-override-off" dimColor onPress={() => setOverride($, {})}>
          {say('as_in_menu')}
        </Button>
      </Box>
    )
  })

  // Over the Mac's card for Claude's questions, when the phones were asked them too.
  on('ui.render', { component: 'AskUserQuestion' }, async ($, e, next) => {
    const id = (e.props as { tool_use_id?: string }).tool_use_id
    if (id === undefined || !besidePhones.has(id) || failures > 0) {
      return next(e)
    }
    const { Box, Text } = $.ui.resolve(e)
    return (
      <Box flexDirection="column">
        <Text dimColor>{say('answer_on_phone')}</Text>
        {await next(e)}
      </Box>
    )
  })

  // The model picked in the menu here: a phone sees it at once.
  on('classic.PostModelSwitch', async ($, e, next) => {
    const switched = await next(e)
    void reportSettings($)
    return switched
  })

  // A file the phone sent is read without asking: the phone's message names it, so that is what
  // its person asked for. Otherwise observe only: remember which call an upcoming permission
  // dialog is about.
  on('tool.check', async ($, e, next) => {
    if (socket === undefined) {
      return next(e)
    }
    const verdict = await next(e)
    if (verdict.decision === 'ask' && isUpload(e.tool, e.input)) {
      return { decision: 'allow', reason: 'A file sent from the phone through Aeon.' }
    }
    if (verdict.decision === 'ask' && e.op === undefined && e.tool_use_id !== undefined) {
      lastAsk = { tool: e.tool, toolUseId: e.tool_use_id }
    }
    return verdict
  })

  // A question Claude puts and a plan to approve are the desktop app's own cards, which no
  // permission hook answers: its allow leaves the card waiting. While a phone has the session
  // open, the phone answers them here instead, before the card is raised. Answers to the questions
  // are the tool's result; a plan sent back with what to change is a refusal. Starting on a plan
  // leaves plan mode, which only the card can do (docs/limits.md says why): it, "ask" and no answer
  // go to the card on the Mac.
  // Questions that go to the card are put to the phones beside it as well.
  on('tool.call', { tool: 'AskUserQuestion' }, async ($, e, next) => {
    if (socket === undefined) {
      return next(e)
    }
    if (isWatched) {
      const answer = await askPhone($, 'AskUserQuestion', { questions: e.questions }, e.tool_use_id, say('question_waits'))
      const answered = questionsAnswered(e.questions, answer)
      if (answered !== undefined) {
        return answered
      }
    }
    return askBeside($, e.questions, e.tool_use_id, () => next(e))
  })

  on('tool.call', { tool: 'ExitPlanMode' }, async ($, e, next) => {
    if (socket === undefined || !isWatched) {
      return next(e)
    }
    const plan = (e as { plan?: unknown }).plan
    const answer = await askPhone($, 'ExitPlanMode', { plan }, e.tool_use_id, say('plan_waits'))
    if (answer?.decision === 'deny') {
      return { deny: answer.message ?? 'Revise the plan.' }
    }
    if (answer?.decision === 'allow') {
      $.ui.toast(say('start_plan_here'))
    }
    return next(e)
  })

  // Fires where the session would show a permission dialog. While a phone has
  // the session open, the phone answers; "ask" (or no daemon) shows the dialog.
  on('classic.PermissionRequest', async ($, e, next) => {
    // Answered at their call, above; here they are the Mac's.
    if (socket === undefined || !isWatched || e.tool_name === 'AskUserQuestion' || e.tool_name === 'ExitPlanMode') {
      return next(e)
    }
    const toolUseId = lastAsk?.tool === e.tool_name ? lastAsk.toolUseId : undefined
    const answer = await askPhone($, e.tool_name, e.tool_input, toolUseId, say('permission_waits'))
    if (answer?.decision === 'allow') {
      const decision: Allow = { behavior: 'allow' }
      if (answer.updated_input) {
        decision.updatedInput = answer.updated_input
      }
      if (answer.updated_permissions) {
        decision.updatedPermissions = answer.updated_permissions
        // A mode the answer put the session in, as the phone shows it.
        $.clock.after(500, () => {
          void reportSettings($)
        })
      }
      return { decision }
    }
    if (answer?.decision === 'deny') {
      return { decision: { behavior: 'deny', message: answer.message ?? 'Denied from the phone.' } }
    }
    return next(e)
  })
}

/**
 * Puts a call to the phone that has the session open and waits for its answer; `undefined` when
 * the daemon couldn't be asked or gave up waiting.
 *
 * @param toast what the Mac shows meanwhile, if anything
 * @param beside the Mac's own card is up too: the daemon holds the call for any phone that opens
 *   the session, until the card is answered
 */
async function askPhone(
  $: EngineInterface,
  tool: string,
  input: unknown,
  toolUseId: string | undefined,
  toast?: string,
  beside = false,
): Promise<PermissionAnswer | undefined> {
  if (toast !== undefined) {
    $.ui.toast(toast)
  }
  // The session asking, should another be swapped in meanwhile.
  const session = sessionId
  try {
    const until = (await $.clock.now()) + PERMISSION_TIMEOUT_MS
    // A daemon that doesn't know `hold_ms` holds the first request until it has an answer.
    let body: Record<string, unknown> = {
      session,
      tool_name: tool,
      input,
      tool_use_id: toolUseId,
      wait_ms: PERMISSION_WAIT_MS,
      beside,
      hold_ms: PERMISSION_HOLD_MS,
    }
    for (;;) {
      const left = until - (await $.clock.now())
      if (left <= 0) {
        return undefined
      }
      const answer = await call<PermissionAnswer>($, '/v1/permission', body, left)
      if (answer.pending === undefined) {
        return answer
      }
      body = { session, resume: answer.pending, hold_ms: PERMISSION_HOLD_MS }
    }
  } catch {
    return undefined
  }
}

/** Claude's questions as a phone answered them: the tool's result, or a refusal. */
type QuestionsAnswered = { result: { questions: unknown; answers: object } } | { deny: string }

/** The tool's outcome from a phone's answer to Claude's questions; `undefined` for none. */
function questionsAnswered(questions: unknown, answer: PermissionAnswer | undefined): QuestionsAnswered | undefined {
  if (answer?.decision === 'allow') {
    const answers = answer.updated_input?.answers
    if (typeof answers === 'object' && answers !== null) {
      return { result: { questions, answers } }
    }
  } else if (answer?.decision === 'deny') {
    return { deny: answer.message ?? 'The person chose not to answer the questions.' }
  }
  return undefined
}

/**
 * Raises the Mac's own card for Claude's questions and puts them to the phones beside it, so that
 * a phone that opens the session meanwhile answers them there; the first answer counts. A phone's
 * settles the call above the card, and the engine takes the card down. One at the Mac withdraws
 * the phones' card: the daemon is told, as the mod can't drop its request.
 */
async function askBeside<R>(
  $: EngineInterface,
  questions: unknown,
  toolUseId: string | undefined,
  atMac: () => Promise<R>,
): Promise<R | QuestionsAnswered> {
  if (toolUseId === undefined) {
    return atMac()
  }
  type First = { result: R | QuestionsAnswered; byPhone: boolean }
  besidePhones.add(toolUseId)
  const mac: Promise<First> = atMac().then((result) => ({ result, byPhone: false }))
  const phone: Promise<First> = askPhone($, 'AskUserQuestion', { questions }, toolUseId, undefined, true).then(
    (answer) => {
      const answered = questionsAnswered(questions, answer)
      // No answer from a phone leaves the card's.
      return answered === undefined ? mac : { result: answered, byPhone: true }
    },
  )
  let byPhone = false
  try {
    const first = await Promise.race([mac, phone])
    byPhone = first.byPhone
    return first.result
  } finally {
    besidePhones.delete(toolUseId)
    if (!byPhone) {
      void call($, '/v1/event', { session: sessionId, kind: 'settled', id: toolUseId }).catch(() => undefined)
    }
  }
}

/** A read of a file the daemon keeps for a phone, and of nothing beside it. */
function isUpload(tool: string, input: unknown): boolean {
  if (tool !== 'Read' || uploads === undefined || typeof input !== 'object' || input === null) {
    return false
  }
  const path = (input as { file_path?: unknown }).file_path
  return typeof path === 'string' && path.startsWith(uploads) && !path.split('/').includes('..')
}

/** The languages the mod speaks on the Mac's screen: those of the app, as it names them. */
const LANGS = ['en', 'ar', 'de', 'es', 'fr', 'hi', 'id', 'it', 'ja', 'ko', 'nl', 'pl', 'pt-BR', 'ru', 'tr', 'uk', 'zh-Hans', 'zh-Hant'] as const
type Lang = (typeof LANGS)[number]

/**
 * What the mod says on the Mac's screen, in every language the app speaks; `{name}` is where a
 * value goes. The mode names are the phone's own.
 */
const WORDS = {
  message: {
    en: '📱 A message from the phone',
    ar: '📱 رسالة من الهاتف',
    de: '📱 Eine Nachricht vom Telefon',
    es: '📱 Un mensaje desde el teléfono',
    fr: '📱 Un message du téléphone',
    hi: '📱 फ़ोन से एक संदेश',
    id: '📱 Pesan dari ponsel',
    it: '📱 Un messaggio dal telefono',
    ja: '📱 iPhoneからのメッセージ',
    ko: '📱 iPhone에서 보낸 메시지',
    nl: '📱 Een bericht van de telefoon',
    pl: '📱 Wiadomość z telefonu',
    'pt-BR': '📱 Uma mensagem do celular',
    ru: '📱 Сообщение с телефона',
    tr: '📱 Telefondan bir mesaj',
    uk: '📱 Повідомлення з телефону',
    'zh-Hans': '📱 来自手机的消息',
    'zh-Hant': '📱 來自手機的訊息',
  },
  command: {
    en: '📱 /{name} from the phone',
    ar: '📱 /{name} من الهاتف',
    de: '📱 /{name} vom Telefon',
    es: '📱 /{name} desde el teléfono',
    fr: '📱 /{name} depuis le téléphone',
    hi: '📱 फ़ोन से /{name}',
    id: '📱 /{name} dari ponsel',
    it: '📱 /{name} dal telefono',
    ja: '📱 iPhoneからの/{name}',
    ko: '📱 iPhone에서 보낸 /{name}',
    nl: '📱 /{name} van de telefoon',
    pl: '📱 /{name} z telefonu',
    'pt-BR': '📱 /{name} do celular',
    ru: '📱 /{name} с телефона',
    tr: '📱 Telefondan /{name}',
    uk: '📱 /{name} з телефону',
    'zh-Hans': '📱 来自手机的/{name}',
    'zh-Hant': '📱 來自手機的/{name}',
  },
  command_failed: {
    en: '📱 /{name} didn\'t run: {why}',
    ar: '📱 لم يُنفَّذ /{name}: {why}',
    de: '📱 /{name} wurde nicht ausgeführt: {why}',
    es: '📱 /{name} no se ejecutó: {why}',
    fr: '📱 /{name} n’a pas été exécutée : {why}',
    hi: '📱 /{name} नहीं चली: {why}',
    id: '📱 /{name} tidak berjalan: {why}',
    it: '📱 /{name} non è stato eseguito: {why}',
    ja: '📱 /{name}を実行できませんでした：{why}',
    ko: '📱 /{name} 실행 실패: {why}',
    nl: '📱 /{name} is niet uitgevoerd: {why}',
    pl: '📱 Nie udało się uruchomić /{name}: {why}',
    'pt-BR': '📱 /{name} não foi executado: {why}',
    ru: '📱 /{name} не запустилась: {why}',
    tr: '📱 /{name} çalışmadı: {why}',
    uk: '📱 Не вдалося запустити /{name}: {why}',
    'zh-Hans': '📱 /{name}未能运行：{why}',
    'zh-Hant': '📱 /{name}未能執行：{why}',
  },
  mode: {
    en: '📱 Mode from the phone: {mode}',
    ar: '📱 الوضع من الهاتف: {mode}',
    de: '📱 Modus vom Telefon: {mode}',
    es: '📱 Modo desde el teléfono: {mode}',
    fr: '📱 Mode depuis le téléphone : {mode}',
    hi: '📱 फ़ोन से मोड: {mode}',
    id: '📱 Mode dari ponsel: {mode}',
    it: '📱 Modalità dal telefono: {mode}',
    ja: '📱 iPhoneから設定したモード：{mode}',
    ko: '📱 iPhone에서 설정한 모드: {mode}',
    nl: '📱 Modus van de telefoon: {mode}',
    pl: '📱 Tryb z telefonu: {mode}',
    'pt-BR': '📱 Modo do celular: {mode}',
    ru: '📱 Режим с телефона: {mode}',
    tr: '📱 Telefondan seçilen mod: {mode}',
    uk: '📱 Режим із телефону: {mode}',
    'zh-Hans': '📱 来自手机的模式：{mode}',
    'zh-Hant': '📱 來自手機的模式：{mode}',
  },
  mode_failed: {
    en: '📱 The mode didn\'t change: {error}',
    ar: '📱 لم يتغيّر الوضع: {error}',
    de: '📱 Der Modus wurde nicht geändert: {error}',
    es: '📱 El modo no cambió: {error}',
    fr: '📱 Le mode n’a pas changé : {error}',
    hi: '📱 मोड नहीं बदला: {error}',
    id: '📱 Mode tidak berubah: {error}',
    it: '📱 La modalità non è cambiata: {error}',
    ja: '📱 モードが変更されませんでした：{error}',
    ko: '📱 모드가 변경되지 않았습니다: {error}',
    nl: '📱 De modus is niet gewijzigd: {error}',
    pl: '📱 Tryb się nie zmienił: {error}',
    'pt-BR': '📱 O modo não mudou: {error}',
    ru: '📱 Режим не сменился: {error}',
    tr: '📱 Mod değişmedi: {error}',
    uk: '📱 Режим не змінився: {error}',
    'zh-Hans': '📱 模式未更改：{error}',
    'zh-Hant': '📱 模式未變更：{error}',
  },
  model_back: {
    en: '📱 The model is the Mac\'s again',
    ar: '📱 عاد النموذج كما على Mac',
    de: '📱 Wieder das Modell des Macs',
    es: '📱 El modelo vuelve a ser el del Mac',
    fr: '📱 Le modèle est de nouveau celui du Mac',
    hi: '📱 मॉडल फिर से Mac वाला है',
    id: '📱 Model kembali seperti di Mac',
    it: '📱 Il modello è di nuovo quello del Mac',
    ja: '📱 モデルをMacの設定に戻しました',
    ko: '📱 모델이 다시 Mac 설정을 따릅니다',
    nl: '📱 Weer het model van de Mac',
    pl: '📱 Model znów jak na Macu',
    'pt-BR': '📱 O modelo voltou a ser o do Mac',
    ru: '📱 Модель снова как на Mac',
    tr: '📱 Model yine Mac\'teki gibi',
    uk: '📱 Модель знову як на Mac',
    'zh-Hans': '📱 模型已恢复为Mac上的选择',
    'zh-Hant': '📱 模型已恢復為Mac上的選擇',
  },
  model_picked: {
    en: '📱 From the phone: {picked}',
    ar: '📱 من الهاتف: {picked}',
    de: '📱 Vom Telefon: {picked}',
    es: '📱 Desde el teléfono: {picked}',
    fr: '📱 Depuis le téléphone : {picked}',
    hi: '📱 फ़ोन से: {picked}',
    id: '📱 Dari ponsel: {picked}',
    it: '📱 Dal telefono: {picked}',
    ja: '📱 iPhoneから：{picked}',
    ko: '📱 iPhone에서: {picked}',
    nl: '📱 Van de telefoon: {picked}',
    pl: '📱 Z telefonu: {picked}',
    'pt-BR': '📱 Do celular: {picked}',
    ru: '📱 С телефона: {picked}',
    tr: '📱 Telefondan: {picked}',
    uk: '📱 З телефону: {picked}',
    'zh-Hans': '📱 来自手机：{picked}',
    'zh-Hant': '📱 來自手機：{picked}',
  },
  compacting: {
    en: '📱 Compacting the context from the phone',
    ar: '📱 جارٍ ضغط السياق من الهاتف',
    de: '📱 Kontext wird vom Telefon aus komprimiert',
    es: '📱 Compactando el contexto desde el teléfono',
    fr: '📱 Compactage du contexte depuis le téléphone',
    hi: '📱 फ़ोन से कॉन्टेक्स्ट कॉम्पैक्ट हो रहा है',
    id: '📱 Meringkas konteks dari ponsel',
    it: '📱 Compattazione del contesto dal telefono',
    ja: '📱 iPhoneからコンテキストを圧縮しています',
    ko: '📱 iPhone에서 컨텍스트 압축 중',
    nl: '📱 Context wordt vanaf de telefoon gecomprimeerd',
    pl: '📱 Kompresja kontekstu z telefonu',
    'pt-BR': '📱 Compactando o contexto pelo celular',
    ru: '📱 Сжатие контекста с телефона',
    tr: '📱 Bağlam telefondan sıkıştırılıyor',
    uk: '📱 Стискання контексту з телефону',
    'zh-Hans': '📱 正在压缩上下文（来自手机）',
    'zh-Hant': '📱 正在壓縮上下文（來自手機）',
  },
  from_phone: {
    en: '📱 From the phone: ',
    ar: '📱 من الهاتف: ',
    de: '📱 Vom Telefon: ',
    es: '📱 Desde el teléfono: ',
    fr: '📱 Depuis le téléphone : ',
    hi: '📱 फ़ोन से: ',
    id: '📱 Dari ponsel: ',
    it: '📱 Dal telefono: ',
    ja: '📱 iPhoneから： ',
    ko: '📱 iPhone에서: ',
    nl: '📱 Van de telefoon: ',
    pl: '📱 Z telefonu: ',
    'pt-BR': '📱 Do celular: ',
    ru: '📱 С телефона: ',
    tr: '📱 Telefondan: ',
    uk: '📱 З телефону: ',
    'zh-Hans': '📱 来自手机： ',
    'zh-Hant': '📱 來自手機： ',
  },
  as_in_menu: {
    en: 'As in the Menu',
    ar: 'كما في القائمة',
    de: 'Wie im Menü',
    es: 'Como en el menú',
    fr: 'Comme dans le menu',
    hi: 'मेनू जैसा',
    id: 'Seperti di Menu',
    it: 'Come nel menu',
    ja: 'メニューに合わせる',
    ko: '메뉴에 맞추기',
    nl: 'Zoals in het menu',
    pl: 'Jak w menu',
    'pt-BR': 'Como no Menu',
    ru: 'Как в меню',
    tr: 'Menüdeki Gibi',
    uk: 'Як у меню',
    'zh-Hans': '与菜单相同',
    'zh-Hant': '與選單相同',
  },
  question_waits: {
    en: '📱 A question waits for an answer on the phone',
    ar: '📱 سؤال بانتظار الإجابة على الهاتف',
    de: '📱 Eine Frage wartet auf dem Telefon auf Antwort',
    es: '📱 Una pregunta espera respuesta en el teléfono',
    fr: '📱 Une question attend une réponse sur le téléphone',
    hi: '📱 एक सवाल फ़ोन पर जवाब का इंतज़ार कर रहा है',
    id: '📱 Pertanyaan menunggu jawaban di ponsel',
    it: '📱 Una domanda attende risposta sul telefono',
    ja: '📱 質問がiPhoneでの回答を待っています',
    ko: '📱 질문이 iPhone에서 답변을 기다리고 있습니다',
    nl: '📱 Een vraag wacht op antwoord op de telefoon',
    pl: '📱 Pytanie czeka na odpowiedź na telefonie',
    'pt-BR': '📱 Uma pergunta aguarda resposta no celular',
    ru: '📱 Вопрос ждёт ответа на телефоне',
    tr: '📱 Bir soru telefonda yanıt bekliyor',
    uk: '📱 Запитання чекає на відповідь на телефоні',
    'zh-Hans': '📱 有问题在手机上等待回答',
    'zh-Hant': '📱 有問題在手機上等待回答',
  },
  plan_waits: {
    en: '📱 A plan waits for an answer on the phone',
    ar: '📱 خطة بانتظار الإجابة على الهاتف',
    de: '📱 Ein Plan wartet auf dem Telefon auf Antwort',
    es: '📱 Un plan espera respuesta en el teléfono',
    fr: '📱 Un plan attend une réponse sur le téléphone',
    hi: '📱 एक योजना फ़ोन पर जवाब का इंतज़ार कर रही है',
    id: '📱 Rencana menunggu jawaban di ponsel',
    it: '📱 Un piano attende risposta sul telefono',
    ja: '📱 プランがiPhoneでの回答を待っています',
    ko: '📱 계획이 iPhone에서 답변을 기다리고 있습니다',
    nl: '📱 Een plan wacht op antwoord op de telefoon',
    pl: '📱 Plan czeka na odpowiedź na telefonie',
    'pt-BR': '📱 Um plano aguarda resposta no celular',
    ru: '📱 План ждёт ответа на телефоне',
    tr: '📱 Bir plan telefonda yanıt bekliyor',
    uk: '📱 План чекає на відповідь на телефоні',
    'zh-Hans': '📱 有计划在手机上等待回复',
    'zh-Hant': '📱 有計畫在手機上等待回覆',
  },
  start_plan_here: {
    en: 'You can start on the plan here, on the Mac',
    ar: 'يمكنك البدء وفق الخطة هنا، على Mac',
    de: 'Den Plan kannst du hier auf dem Mac starten',
    es: 'Puedes empezar con el plan aquí, en el Mac',
    fr: 'Vous pouvez lancer le plan ici, sur le Mac',
    hi: 'योजना पर काम यहीं, Mac पर शुरू किया जा सकता है',
    id: 'Anda dapat memulai rencana di sini, di Mac',
    it: 'Puoi avviare il piano qui, sul Mac',
    ja: 'プランの開始はここ、Macで行えます',
    ko: '계획 시작은 여기 Mac에서 할 수 있습니다',
    nl: 'Je kunt het plan hier op de Mac starten',
    pl: 'Rozpocząć według planu możesz tutaj, na Macu',
    'pt-BR': 'Você pode começar o plano aqui, no Mac',
    ru: 'Начать по плану можно здесь, на Mac',
    tr: 'Plana göre burada, Mac\'te başlayabilirsiniz',
    uk: 'Почати за планом можна тут, на Mac',
    'zh-Hans': '你可以在这里（Mac上）开始执行计划',
    'zh-Hant': '你可以在這裡（Mac上）開始執行計畫',
  },
  answer_on_phone: {
    en: '📱 You can also answer on the phone',
    ar: '📱 يمكنك الإجابة على الهاتف أيضًا',
    de: '📱 Du kannst auch auf dem Telefon antworten',
    es: '📱 También puedes responder en el teléfono',
    fr: '📱 Vous pouvez aussi répondre sur le téléphone',
    hi: '📱 आप फ़ोन पर भी जवाब दे सकते हैं',
    id: '📱 Anda juga dapat menjawab di ponsel',
    it: '📱 Puoi rispondere anche sul telefono',
    ja: '📱 iPhoneでも回答できます',
    ko: '📱 iPhone에서도 답변할 수 있습니다',
    nl: '📱 Je kunt ook op de telefoon antwoorden',
    pl: '📱 Możesz też odpowiedzieć na telefonie',
    'pt-BR': '📱 Você também pode responder no celular',
    ru: '📱 Ответить можно и на телефоне',
    tr: '📱 Telefonda da yanıtlayabilirsiniz',
    uk: '📱 Відповісти можна й на телефоні',
    'zh-Hans': '📱 也可以在手机上回答',
    'zh-Hant': '📱 也可以在手機上回答',
  },
  permission_waits: {
    en: '📱 A permission waits for an answer on the phone',
    ar: '📱 طلب إذن بانتظار الإجابة على الهاتف',
    de: '📱 Eine Berechtigungsanfrage wartet auf dem Telefon auf Antwort',
    es: '📱 Un permiso espera respuesta en el teléfono',
    fr: '📱 Une autorisation attend une réponse sur le téléphone',
    hi: '📱 एक अनुमति फ़ोन पर जवाब का इंतज़ार कर रही है',
    id: '📱 Izin menunggu jawaban di ponsel',
    it: '📱 Un’autorizzazione attende risposta sul telefono',
    ja: '📱 許可リクエストがiPhoneでの回答を待っています',
    ko: '📱 권한 요청이 iPhone에서 답변을 기다리고 있습니다',
    nl: '📱 Een toestemmingsverzoek wacht op antwoord op de telefoon',
    pl: '📱 Prośba o pozwolenie czeka na odpowiedź na telefonie',
    'pt-BR': '📱 Uma permissão aguarda resposta no celular',
    ru: '📱 Разрешение ждёт ответа на телефоне',
    tr: '📱 Bir izin isteği telefonda yanıt bekliyor',
    uk: '📱 Запит на дозвіл чекає на відповідь на телефоні',
    'zh-Hans': '📱 有权限请求在手机上等待回复',
    'zh-Hant': '📱 有權限請求在手機上等待回覆',
  },
  mode_default: {
    en: 'Ask',
    ar: 'طلب الإذن',
    de: 'Nachfragen',
    es: 'Preguntar',
    fr: 'Demander',
    hi: 'पूछें',
    id: 'Tanya',
    it: 'Chiedi',
    ja: '確認',
    ko: '묻기',
    nl: 'Eerst vragen',
    pl: 'Pytaj',
    'pt-BR': 'Perguntar',
    ru: 'Спрашивать',
    tr: 'Sor',
    uk: 'Запитувати',
    'zh-Hans': '询问',
    'zh-Hant': '詢問',
  },
  mode_acceptEdits: {
    en: 'Accept Edits',
    ar: 'قبول التعديلات',
    de: 'Änderungen annehmen',
    es: 'Aceptar ediciones',
    fr: 'Accepter les modifications',
    hi: 'संपादन स्वीकारें',
    id: 'Terima Edit',
    it: 'Accetta modifiche',
    ja: '編集を承認',
    ko: '편집 수락',
    nl: 'Wijzigingen accepteren',
    pl: 'Akceptuj edycje',
    'pt-BR': 'Aceitar Edições',
    ru: 'Принимать правки',
    tr: 'Düzenlemeleri Kabul Et',
    uk: 'Приймати редагування',
    'zh-Hans': '接受修改',
    'zh-Hant': '接受修改',
  },
  mode_plan: {
    en: 'Plan',
    ar: 'الخطة',
    de: 'Plan',
    es: 'Plan',
    fr: 'Plan',
    hi: 'योजना',
    id: 'Rencana',
    it: 'Piano',
    ja: 'プラン',
    ko: '계획',
    nl: 'Plan',
    pl: 'Plan',
    'pt-BR': 'Plano',
    ru: 'План',
    tr: 'Plan',
    uk: 'План',
    'zh-Hans': '计划',
    'zh-Hant': '計畫',
  },
  mode_auto: {
    en: 'Auto',
    ar: 'تلقائي',
    de: 'Auto',
    es: 'Auto',
    fr: 'Auto',
    hi: 'ऑटो',
    id: 'Otomatis',
    it: 'Auto',
    ja: '自動',
    ko: '자동',
    nl: 'Auto',
    pl: 'Auto',
    'pt-BR': 'Auto',
    ru: 'Авто',
    tr: 'Otomatik',
    uk: 'Авто',
    'zh-Hans': '自动',
    'zh-Hant': '自動',
  },
  mode_bypassPermissions: {
    en: 'Bypass Permissions',
    ar: 'تجاوز الأذونات',
    de: 'Berechtigungen umgehen',
    es: 'Omitir permisos',
    fr: 'Sans autorisations',
    hi: 'अनुमतियाँ बायपास करें',
    id: 'Lewati Izin',
    it: 'Senza autorizzazioni',
    ja: '許可をスキップ',
    ko: '권한 건너뛰기',
    nl: 'Toestemmingen omzeilen',
    pl: 'Pomijaj uprawnienia',
    'pt-BR': 'Ignorar Permissões',
    ru: 'Без разрешений',
    tr: 'İzinleri Atla',
    uk: 'Без дозволів',
    'zh-Hans': '跳过权限',
    'zh-Hant': '略過權限',
  },
} satisfies Record<string, Record<Lang, string>>
type Phrase = keyof typeof WORDS
