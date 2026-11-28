import type { ContextCategory, EngineInterface, ModelEffort, PermissionRequestDecision, Register } from 'claude-code'
import { atom, read, update } from 'claude-code'
import type { Override } from '../types'

// Talks to aeond, the Aeon daemon, over bridge.sock in its home
// (HTTP over a Unix socket; the protocol is in the daemon's desktop.rs).
// Every call fails quietly when the daemon is not running: the session then
// behaves exactly as without this mod.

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
/** A report must never hold the session up. */
const REPORT_BUDGET_MS = 300

type Command =
  | { kind: 'message'; id: string; text: string }
  | { kind: 'interrupt'; id: string }
  | { kind: 'compact'; id: string }
  | { kind: 'mode'; id: string; mode: string }
  | { kind: 'override'; id: string; model?: string | null; effort?: string | null; title?: string | null }

type PollAnswer = { commands?: Command[]; watched?: boolean }

type Allow = Extract<PermissionRequestDecision, { behavior: 'allow' }>

type PermissionAnswer = {
  decision?: 'allow' | 'deny' | 'ask'
  message?: string | null
  /** The phone's answers to Claude's questions: the tool's input with `answers`. */
  updated_input?: Allow['updatedInput'] | null
  /** The mode a plan goes on in: `setMode` after ExitPlanMode. */
  updated_permissions?: Allow['updatedPermissions'] | null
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

/**
 * What a phone put over the Mac's model and effort for this session's requests. The desktop app
 * lets no session change its own model or effort (`set_session_model` refuses "self"), so the mod
 * changes them in each request instead, and says so over the prompt there: the app's menu goes on
 * showing its own. In the session's state, so a reload of the mod keeps it; a new process (Claude
 * started again) starts without.
 */
const overridden = atom({ plugin: 'aeon', key: 'override' } as const, null)

/** The desktop app's own tools, which every session of it has: its menus, as calls. */
const DESKTOP_TOOLS = 'ccd_session_mgmt'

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
async function poll($: EngineInterface): Promise<void> {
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
      // `compacts`: this mod takes `compact` (`$.session.compact()`); the first ones took it for a stop.
      { session: sessionId, cwd, surface, busy, watched: isWatched, wait_ms: POLL_WAIT_MS, compacts: true },
      POLL_WAIT_MS + POLL_GRACE_MS,
    )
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
        $.ui.toast(say('📱 A message from the phone', '📱 Сообщение с телефона'))
        // Not awaited: it resolves only once the turn starts, and polling must go on.
        void submit($, command.text)
      } else if (command.kind === 'compact') {
        // Not awaited either: a compaction takes a minute.
        void compact($)
      } else if (command.kind === 'mode') {
        void setMode($, command.mode)
      } else if (command.kind === 'override') {
        void setOverride($, { model: command.model ?? undefined, effort: command.effort ?? undefined, title: command.title ?? undefined })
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
  $.clock.after(Math.max(1, wait), () => {
    void poll($)
  })
}

/**
 * Submits a phone's message as if typed here: `/name args` runs that slash command, as the prompt
 * box would, when the session has one of that name; anything else is a prompt.
 */
async function submit($: EngineInterface, text: string): Promise<void> {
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
      $.ui.toast(say(`📱 /${name} from the phone`, `📱 /${name} с телефона`))
      await $.command.run({ command: name, args }).catch((e: unknown) => {
        // Said here at least, rather than lost.
        const why = e instanceof Error ? e.message : String(e)
        $.ui.toast(say(`📱 /${name} didn't run: ${why}`, `📱 /${name} не запустилась: ${why}`))
      })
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
    const parts = context.breakdown === undefined ? undefined : contextParts(context.breakdown.categories)
    await call($, '/v1/context', { session: sessionId, tokens: context.tokens, window: context.window, parts })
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
 * The desktop app tells them (`get_session` of "self"); a terminal has no such tools, and only
 * the model is known there.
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
 * Whether the mod speaks Russian on the Mac's screen: the session's locale is Russian, as a terminal
 * or the desktop app passes it on. English otherwise. Read once, as the session starts.
 */
let russian = false

/** What the mod says on the Mac's screen, in its language. What it says to Claude is English. */
function say(en: string, ru: string): string {
  return russian ? ru : en
}

/** Tells the daemon, for the phone, why what it asked for did not happen. */
async function refuse($: EngineInterface, error: string): Promise<void> {
  await call($, '/v1/event', { session: sessionId, kind: 'refused', error }).catch(() => undefined)
}

/** The modes as the phone names them, in English and Russian. */
const MODE_TITLES: Record<string, [string, string]> = {
  default: ['Ask', 'Спрашивать'],
  acceptEdits: ['Accept Edits', 'Принимать правки'],
  plan: ['Plan', 'План'],
  auto: ['Auto', 'Авто'],
  bypassPermissions: ['Bypass Permissions', 'Без разрешений'],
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
    const [en, ru] = MODE_TITLES[mode] ?? [mode, mode]
    $.ui.toast(say(`📱 Mode from the phone: ${en}`, `📱 Режим с телефона: ${ru}`))
  } else {
    $.ui.toast(say(`📱 The mode didn't change: ${error}`, `📱 Режим не сменился: ${error}`))
    await refuse($, error)
  }
  await reportSettings($)
}

/** Puts a phone's model and effort over the Mac's, or takes them off (neither given). */
async function setOverride($: EngineInterface, override: Override): Promise<void> {
  const value = override.model === undefined && override.effort === undefined ? null : override
  await update($, overridden, () => value)
  const picked = value === null ? '' : (value.title ?? value.model ?? value.effort)
  $.ui.toast(value === null
    ? say("📱 The model is the Mac's again", '📱 Модель снова как на Mac')
    : say(`📱 From the phone: ${picked}`, `📱 С телефона: ${picked}`))
  await reportSettings($)
}

/**
 * Compacts the conversation for a phone, as `/compact` would, with what the summary should keep
 * when it was typed after `/compact`, and tells the daemon how it went.
 */
async function compact($: EngineInterface, instructions?: string): Promise<void> {
  $.ui.toast(say('📱 Compacting the context from the phone', '📱 Сжатие контекста с телефона'))
  let error: string | undefined
  try {
    const result = await $.session.compact(instructions === undefined ? undefined : { instructions })
    error = result.skip
  } catch (e) {
    error = e instanceof Error ? e.message : String(e)
  }
  await call($, '/v1/event', { session: sessionId, kind: 'compacted', error }).catch(() => undefined)
  void reportContext($)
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
  russian = locale.toLowerCase().startsWith('ru')
  const home = (await $.env.get('AEON_HOME')) ?? (await daemonHome($))
  socket = `${home}/bridge.sock`
  uploads = `${home}/uploads/`
  surface = surfaces[0] ?? null
  cwd = await $.session.cwd()
  sessionId = await $.session.id()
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

  on('session.end', async ($, e, next) => {
    await report($, 'end')
    return next(e)
  })

  on('turn.start', async ($, e, next) => {
    const started = await next(e)
    if (e.agentId === undefined) {
      busy = true
      turnId = e.turnId
      // Not awaited: the turn goes on whatever the daemon is doing.
      void report($, 'turn_start')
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
        <Text dimColor>{say('📱 From the phone: ', '📱 С телефона: ')}{title}</Text>
        <Button key="aeon-override-off" dimColor onPress={() => setOverride($, {})}>
          {say('As in the Menu', 'Как в меню')}
        </Button>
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
  // leaves plan mode, which only the card can do: it, "ask" and no answer go to the card on the Mac.
  on('tool.call', { tool: 'AskUserQuestion' }, async ($, e, next) => {
    if (socket === undefined || !isWatched) {
      return next(e)
    }
    const answer = await askPhone($, 'AskUserQuestion', { questions: e.questions }, e.tool_use_id, say('📱 A question waits for an answer on the phone', '📱 Вопрос ждёт ответа на телефоне'))
    if (answer?.decision === 'allow') {
      const answers = answer.updated_input?.answers
      if (typeof answers === 'object' && answers !== null) {
        return { result: { questions: e.questions, answers } }
      }
    } else if (answer?.decision === 'deny') {
      return { deny: answer.message ?? 'The person chose not to answer the questions.' }
    }
    return next(e)
  })

  on('tool.call', { tool: 'ExitPlanMode' }, async ($, e, next) => {
    if (socket === undefined || !isWatched) {
      return next(e)
    }
    const plan = (e as { plan?: unknown }).plan
    const answer = await askPhone($, 'ExitPlanMode', { plan }, e.tool_use_id, say('📱 A plan waits for an answer on the phone', '📱 План ждёт ответа на телефоне'))
    if (answer?.decision === 'deny') {
      return { deny: answer.message ?? 'Revise the plan.' }
    }
    if (answer?.decision === 'allow') {
      $.ui.toast(say('You can start on the plan here, on the Mac', 'Начать по плану можно здесь, на Mac'))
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
    const answer = await askPhone($, e.tool_name, e.tool_input, toolUseId, say('📱 A permission waits for an answer on the phone', '📱 Разрешение ждёт ответа на телефоне'))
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
 */
async function askPhone(
  $: EngineInterface,
  tool: string,
  input: unknown,
  toolUseId: string | undefined,
  toast: string,
): Promise<PermissionAnswer | undefined> {
  $.ui.toast(toast)
  try {
    return await call<PermissionAnswer>(
      $,
      '/v1/permission',
      { session: sessionId, tool_name: tool, input, tool_use_id: toolUseId, wait_ms: PERMISSION_WAIT_MS },
      PERMISSION_TIMEOUT_MS,
    )
  } catch {
    return undefined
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
