// What the aeon mod keeps in a session's `$.state`.

/**
 * A model and effort a phone put over the Mac's for this session's requests, with what the band
 * over the prompt says of them (`Sonnet 5.5 · низкое`). Either may be left to the Mac.
 */
export type Override = { model?: string; effort?: string; title?: string }

declare module 'claude-code' {
  interface PluginState {
    'aeon': {
      /** What a phone put over the Mac's model and effort; null while nothing is. */
      override: Override | null
    }
  }
}
