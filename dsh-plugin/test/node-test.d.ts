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
  export function readFileSync(path: URL, encoding: 'utf8'): string
  export function writeFileSync(path: URL, data: string): void
  export function readdirSync(path: URL): string[]
}
