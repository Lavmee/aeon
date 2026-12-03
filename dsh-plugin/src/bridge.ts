// The connection to aeond's agents.sock: newline-delimited JSON both ways, opened again while
// the daemon is away. An error that escaped here would stop DSH's whole host, so none does.

import { createConnection, type Socket } from 'node:net'
import { homedir } from 'node:os'

import type { Logger } from './dsh.ts'
import type { DaemonFrame, HostFrame } from './protocol.ts'

/** How long the plugin waits before it tries the daemon again. */
const AGAIN = 5_000

export interface BridgeEvents {
  /** The connection opened: say hello and everything after it. */
  connected(): Promise<void>
  heard(frame: DaemonFrame): void
  /** The connection closed: what the daemon followed through it ended with it. */
  lost(): void
}

/** A connection to the daemon, as the host uses it. */
export interface Link {
  start(): void
  stop(): void
  /** Closes the connection and opens a new one at once. */
  reconnect(): void
  connected(): boolean
  send(frame: HostFrame): void
}

export class Bridge implements Link {
  private socket?: Socket
  private open = false
  private buffer = ''
  private timer?: ReturnType<typeof setTimeout>
  private stopped = true
  /** Whether the last try found no daemon, so that the log says it once. */
  private missed = false

  private readonly path: string
  private readonly log: Logger
  private readonly events: BridgeEvents

  constructor(path: string, log: Logger, events: BridgeEvents) {
    this.path = path
    this.log = log
    this.events = events
  }

  start(): void {
    this.stopped = false
    this.connect()
  }

  stop(): void {
    this.stopped = true
    clearTimeout(this.timer)
    this.socket?.destroy()
    this.socket = undefined
    this.open = false
  }

  /** Closes the connection and opens a new one at once. */
  reconnect(): void {
    if (this.stopped) return
    this.socket?.destroy()
  }

  connected(): boolean {
    return this.open
  }

  /** Writes a frame, or drops it while the daemon is away: the next connection says it all anew. */
  send(frame: HostFrame): void {
    if (!this.open) return
    try {
      this.socket?.write(`${JSON.stringify(frame)}\n`)
    } catch (e) {
      this.log.warn('aeon: frame not sent: %s', e instanceof Error ? e.message : String(e))
    }
  }

  private connect(): void {
    if (this.stopped) return
    let socket: Socket
    try {
      socket = createConnection(this.path)
    } catch (e) {
      this.log.warn('aeon: %s', e instanceof Error ? e.message : String(e))
      this.later()
      return
    }
    this.socket = socket
    this.buffer = ''
    socket.setEncoding('utf8')
    socket.on('connect', () => {
      if (this.socket !== socket) return
      this.open = true
      this.missed = false
      this.log.info('aeon: connected to %s', this.path)
      this.events.connected().catch(e => {
        this.log.warn('aeon: hello not finished: %s', e instanceof Error ? e.message : String(e))
        socket.destroy()
      })
    })
    socket.on('data', chunk => {
      if (this.socket === socket) this.read(chunk)
    })
    socket.on('error', error => {
      // No daemon, or one without agent hosts: quiet until it comes.
      if (error.code === 'ENOENT' || error.code === 'ECONNREFUSED') {
        if (!this.missed) this.log.info('aeon: aeond is not running: trying every %ds', AGAIN / 1000)
        this.missed = true
      } else {
        this.log.warn('aeon: %s', error.message)
      }
    })
    socket.on('close', () => {
      if (this.socket !== socket) return
      const was = this.open
      this.socket = undefined
      this.open = false
      if (was) {
        this.log.info('aeon: aeond went away')
        this.events.lost()
      }
      this.later()
    })
  }

  private later(): void {
    clearTimeout(this.timer)
    if (!this.stopped) this.timer = setTimeout(() => this.connect(), AGAIN)
  }

  private read(chunk: string): void {
    this.buffer += chunk
    for (let end = this.buffer.indexOf('\n'); end >= 0; end = this.buffer.indexOf('\n')) {
      const line = this.buffer.slice(0, end).trim()
      this.buffer = this.buffer.slice(end + 1)
      if (line === '') continue
      let frame: DaemonFrame
      try {
        frame = JSON.parse(line)
      } catch {
        this.log.warn('aeon: not a frame: %s', line.slice(0, 120))
        continue
      }
      try {
        this.events.heard(frame)
      } catch (e) {
        this.log.warn('aeon: frame %s not taken: %s', frame.type, e instanceof Error ? e.message : String(e))
      }
    }
  }
}

/**
 * The socket in aeond's home: `AEON_HOME`, else the system's config folder, as the daemon has it
 * (`~/Library/Application Support/aeond` on a Mac, `$XDG_CONFIG_HOME/aeond` or `~/.config/aeond`
 * elsewhere).
 */
export function socketPath(): string {
  const home = process.env.AEON_HOME ?? defaultHome()
  return `${home}/agents.sock`
}

function defaultHome(): string {
  if (process.platform === 'darwin') return `${homedir()}/Library/Application Support/aeond`
  return `${process.env.XDG_CONFIG_HOME ?? `${homedir()}/.config`}/aeond`
}
