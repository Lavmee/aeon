// Node built-in APIs used by the plugin, declared here so the package compiles with no
// dependencies installed.

declare module 'node:crypto' {
  export function randomUUID(): string
}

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
  export function tmpdir(): string
}

declare module 'node:path' {
  export function join(...paths: string[]): string
  export function dirname(path: string): string
  export function basename(path: string): string
  export function isAbsolute(path: string): boolean
  export function resolve(...paths: string[]): string
  export function extname(path: string): string
  export const sep: string
}

declare module 'node:url' {
  export function fileURLToPath(url: string | URL): string
  export function pathToFileURL(path: string): URL
}

declare module 'node:fs' {
  export interface FSWatcher {
    close(): void
  }
  export function watch(
    filename: string,
    listener?: (eventType: 'rename' | 'change', filename: string | null) => void,
  ): FSWatcher
  export function existsSync(path: string): boolean
  export function readFileSync(path: string | URL, encoding: 'utf8'): string
}

declare module 'node:fs/promises' {
  export function readFile(path: string): Promise<Uint8Array>
  export function readFile(path: string, encoding: 'utf8'): Promise<string>
  export function readdir(path: string): Promise<string[]>
  export function stat(path: string): Promise<{ isDirectory(): boolean }>
  export function open(path: string, flags: 'r'): Promise<{
    stat(): Promise<{ size: number }>
    read(bytes: Uint8Array, offset: number, length: number, position: number): Promise<{ bytesRead: number }>
    close(): Promise<void>
  }>
  export function writeFile(path: string, data: string, options?: { flag?: string; mode?: number }): Promise<void>
  export function mkdir(path: string, options?: { recursive?: boolean }): Promise<void>
  export function unlink(path: string): Promise<void>
  export function realpath(path: string): Promise<string>
}

declare module 'node:child_process' {
  export interface ExecFileOptions {
    timeout?: number
    maxBuffer?: number
    env?: { readonly [name: string]: string | undefined }
  }
  export function execFile(
    file: string,
    args: readonly string[],
    options: ExecFileOptions,
    callback: (error: (Error & { code?: number | string }) | null, stdout: string, stderr: string) => void,
  ): void
}

declare const process: {
  readonly env: { readonly [name: string]: string | undefined }
  readonly platform: string
  readonly argv: readonly string[]
  on(event: 'SIGINT' | 'SIGTERM', listener: () => void): void
  exit(code?: number): never
}

declare const Buffer: {
  from(data: Uint8Array): { toString(encoding: 'base64'): string }
}
