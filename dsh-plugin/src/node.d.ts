// The few Node APIs the plugin uses, declared here so that it builds with nothing installed: DSH
// runs it in its own Node, and the package has no dependencies, not even types.

declare module 'node:net' {
  export interface Socket {
    setEncoding(encoding: 'utf8'): this
    write(data: string): boolean
    destroy(): void
    on(event: 'connect' | 'close', listener: () => void): this
    on(event: 'data', listener: (chunk: string) => void): this
    on(event: 'error', listener: (error: Error & { code?: string }) => void): this
  }
  export function createConnection(path: string): Socket
}

declare module 'node:os' {
  export function homedir(): string
}

declare module 'node:module' {
  export function createRequire(from: string): (id: string) => any
}

declare const process: {
  readonly env: { readonly [name: string]: string | undefined }
  readonly platform: string
  readonly argv: readonly string[]
}
