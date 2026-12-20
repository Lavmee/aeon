// What the tests use of Node beyond `src/node.d.ts`.

declare module 'node:test' {
  export function test(name: string, run: () => void | Promise<void>): void
}

declare module 'node:assert/strict' {
  const assert: {
    equal(actual: unknown, expected: unknown, message?: string): void
    deepEqual(actual: unknown, expected: unknown, message?: string): void
    ok(value: unknown, message?: string): asserts value
    rejects(promise: Promise<unknown>, expected?: object, message?: string): Promise<void>
    throws(run: () => unknown, expected?: object | RegExp, message?: string): void
  }
  export default assert
}

declare module 'node:fs' {
  export function readFileSync(path: URL | string, encoding: 'utf8'): string
  export function writeFileSync(path: URL | string, data: string): void
  export function readdirSync(path: URL | string): string[]
  export function mkdtempSync(prefix: string): string
  export function symlinkSync(target: string, path: string): void
  export function mkdirSync(path: string, options?: { recursive?: boolean }): void
  export function rmSync(path: string, options?: { recursive?: boolean; force?: boolean }): void
  export function existsSync(path: string): boolean
}

declare module 'node:child_process' {
  export function execFileSync(
    file: string,
    args?: readonly string[],
    options?: {
      input?: string
      encoding?: 'utf8'
      env?: { readonly [name: string]: string | undefined }
    },
  ): string
}
