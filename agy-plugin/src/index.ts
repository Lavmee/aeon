// Entry point for the Antigravity sidecar serving Antigravity sessions to aeond.

import { LiveAntigravity } from './antigravity.ts'
import { Bridge, socketPath } from './bridge.ts'
import { Host } from './host.ts'

const log = {
  info: (message: string) => console.log(message),
  warn: (message: string) => console.error(message),
}

const host = new Host(new LiveAntigravity(), log, events => new Bridge(socketPath(), log, events))
host.start()

const shutdown = () => {
  host.stop()
  process.exit(0)
}

process.on('SIGINT', shutdown)
process.on('SIGTERM', shutdown)
