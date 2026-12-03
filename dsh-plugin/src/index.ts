// aeon-dsh: Aeon's plugin for DeepSeek Harness. It runs in DSH's host, where DSH's own window is
// served from, and serves the host's sessions to aeond over its agents.sock, so that Aeon's apps
// read, drive and answer them as they do Claude's.

import { createRequire } from 'node:module'

import { Bridge, socketPath } from './bridge.ts'
import { BUNDLE_ID } from './catalog.ts'
import type { Agent, ApprovalOutcome, ApprovalRequest, Context, QuestionsAnswer, QuestionsRequest, SessionEvent, SessionSummary } from './dsh.ts'
import { Host } from './host.ts'

export const name = 'aeon-dsh'
export const inject = ['sessionController', 'commands', 'permissionPresets']

export function apply(ctx: Context): void {
  const log = ctx.logger('aeon')
  const socket = socketPath()
  // On a Mac the daemon starts the app, and the host with it; elsewhere it has no way to.
  const launch = process.platform === 'darwin' ? { type: 'mac_app' as const, bundle_id: BUNDLE_ID } : undefined
  const about = { version: dshVersion(), plugin: ownVersion(), ...(launch === undefined ? {} : { launch }) }
  const host = new Host(ctx, log, about, events => new Bridge(socket, log, events))
  // Every listener catches what it calls: a failure thrown into DSH's host could stop it.
  const safely =
    <A extends unknown[]>(what: string, listener: (...args: A) => void) =>
    (...args: A): void => {
      try {
        listener(...args)
      } catch (e) {
        host.warn(`aeon: ${what}`, e)
      }
    }
  const everywhere = { global: true }

  ctx.on('session/event', safely('event', (session: { id: string }, event: SessionEvent) => host.event(session.id, event)), everywhere)
  ctx.on('api-session/added', safely('added', (summary: SessionSummary) => host.added(summary)), everywhere)
  ctx.on('api-session/removed', safely('removed', (id: string) => host.removed(id)), everywhere)
  ctx.on('api-session/status', safely('status', (id: string, running: boolean) => host.status(id, running)), everywhere)
  ctx.on('api-session/activity', safely('activity', (id: string, at: number) => host.activity(id, at)), everywhere)
  ctx.on(
    'agent/created',
    (payload: { agent: Agent }) => {
      safely('agent', () => host.agentCreated(payload.agent))()
      return undefined
    },
    everywhere,
  )
  ctx.on('commands/change', safely('commands', () => host.commandsChanged()), everywhere)
  ctx.on('llm/models-updated', safely('models', () => host.modelsChanged()), everywhere)
  ctx.on('llm/adapters-updated', safely('models', () => host.modelsChanged()), everywhere)
  // The modes are in the hello: a preset that came later is said in a new one.
  ctx.on('permission-presets/catalog-changed', safely('modes', () => host.reconnect()), everywhere)

  // First, so that the request reaches the phones before DSH's window takes it.
  ctx.on(
    'approval/request',
    function (this: object, request: ApprovalRequest, next: () => Promise<ApprovalOutcome>) {
      return host.decisions.approval(this, request, next)
    },
    { prepend: true },
  )
  ctx.on(
    'user-questions/request',
    function (this: object, request: QuestionsRequest, next: () => Promise<QuestionsAnswer>) {
      return host.decisions.questions(this, request, next)
    },
    { prepend: true },
  )

  ctx.effect(() => {
    host.start()
    return () => host.stop()
  })
}

/**
 * DSH's version, from its package as the host's own entry script resolves it: the plugin lies
 * outside DSH's packages, where it can't.
 */
function dshVersion(): string {
  const entry = process.argv[1]
  return entry === undefined ? 'unknown' : versionOf(entry, '@deepseek-ai/dsh/package.json')
}

/** This plugin's version, from its package next to `lib/`. */
function ownVersion(): string {
  return versionOf(import.meta.url, '../package.json')
}

function versionOf(from: string, manifest: string): string {
  try {
    return String(createRequire(from)(manifest).version)
  } catch {
    return 'unknown'
  }
}

export default { name, inject, apply }
