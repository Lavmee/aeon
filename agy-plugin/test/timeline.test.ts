// Antigravity transcript entries translated into Aeon timeline records, checked against golden
// files (`fixtures/<name>.records.json`) that `proto/tests/agent_host_fixtures.rs` also reads.

import assert from 'node:assert/strict'
import { readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { test } from 'node:test'

import { type TranscriptEntry, Translator, cleanUserInput, errorKind, imagesOf } from '../src/timeline.ts'
import { decodeArgs, toolOf } from '../src/tools.ts'

const fixtures = new URL('./fixtures/', import.meta.url)

for (const file of readdirSync(fixtures).filter(f => f.endsWith('.events.json'))) {
  test(`${file} reads as its golden records`, () => {
    const { cwd, entries } = JSON.parse(readFileSync(new URL(file, fixtures), 'utf8')) as {
      cwd?: string
      entries: TranscriptEntry[]
    }
    const translator = new Translator(cwd)
    const records = entries.map((entry, idx) => translator.record(idx, entry))
    const golden = new URL(file.replace('.events.json', '.records.json'), fixtures)
    if (process.env.UPDATE) writeFileSync(golden, `${JSON.stringify(records, null, 2)}\n`)
    assert.deepEqual(records, JSON.parse(readFileSync(golden, 'utf8')))
  })
}

test('record line numbers follow 0-based file index even when step_index arrives out of order', () => {
  const { entries } = JSON.parse(readFileSync(new URL('turn.events.json', fixtures), 'utf8')) as {
    entries: TranscriptEntry[]
  }
  const translator = new Translator('/work/demo')
  const lines = entries.map((entry, idx) => translator.record(idx, entry).line)
  assert.deepEqual(lines, [0, 1, 2, 3, 4, 5])
})

test('only the first model of each user turn sets the model when no selection is recorded', () => {
  const translator = new Translator()
  translator.record(0, { type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-xhigh' })
  translator.record(1, { type: 'USER_INPUT', source: 'SYSTEM_SDK', content: 'Continue' })
  translator.record(2, { type: 'PLANNER_RESPONSE', model: 'gemini-helium-high', input_tokens: 123 })
  assert.equal(translator.lastModel, 'gemini-4-neon-xhigh')
  assert.equal(translator.lastContextTokens, 123)

  translator.record(3, { type: 'USER_INPUT', content: 'Next' })
  translator.record(4, { type: 'PLANNER_RESPONSE' })
  assert.equal(translator.lastModel, 'gemini-4-neon-xhigh')
  translator.record(5, { type: 'PLANNER_RESPONSE', model: 'claude-opus-5-5-high' })
  assert.equal(translator.lastModel, 'claude-opus-5-5-high')
})

test('decodeArgs unwraps JSON-encoded argument values', () => {
  assert.deepEqual(
    decodeArgs({
      Path: '"/tmp/foo.ts"',
      StartLine: '10',
      Overwrite: 'true',
      RawFallback: 'plain-text',
    }),
    {
      Path: '/tmp/foo.ts',
      StartLine: 10,
      Overwrite: true,
      RawFallback: 'plain-text',
    },
  )
})

test('toolOf maps Antigravity tools and MCP names cleanly', () => {
  assert.deepEqual(
    toolOf('ask_question', {
      questions: [{ question: 'Proceed?', options: ['Yes', 'No'], is_multi_select: false }],
    }),
    {
      name: 'ask_question',
      kind: 'question',
      questions: [{ question: 'Proceed?', options: [{ label: 'Yes' }, { label: 'No' }] }],
    },
  )
  assert.deepEqual(toolOf('invoke_subagent', { Role: 'Code Reviewer', Prompt: 'Check diff\nDetails' }), {
    name: 'invoke_subagent',
    kind: 'agent',
    agent: 'Code Reviewer',
    description: 'Check diff',
    background: true,
  })
  assert.deepEqual(toolOf('mcp_context7_context7_query-docs', { libraryId: '/a/b' }), {
    name: 'context7 · context7_query-docs',
    kind: 'other',
    args: { libraryId: '/a/b' },
  })
})

test('cleanUserInput strips Antigravity XML framing', () => {
  assert.equal(
    cleanUserInput('<USER_REQUEST>\nHello\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nx\n</ADDITIONAL_METADATA>'),
    'Hello',
  )
})

test('imagesOf filters image media in order', () => {
  const imgs = imagesOf({
    type: 'GENERIC',
    media: [
      { mime_type: 'audio/mp3', uri: 'file:///a.mp3' },
      { mime_type: 'image/png', uri: 'file:///a.png' },
      { mime_type: 'image/webp', uri: 'file:///b.webp' },
    ],
  })
  assert.deepEqual(imgs, [
    { uri: 'file:///a.png', mediaType: 'image/png' },
    { uri: 'file:///b.webp', mediaType: 'image/webp' },
  ])
})

test('errorKind maps Antigravity error strings', () => {
  assert.equal(errorKind('HTTP 429 RESOURCE_EXHAUSTED'), 'rate_limit')
  assert.equal(errorKind('401 UNAUTHENTICATED'), 'authentication_failed')
  assert.equal(errorKind('Insufficient quota'), 'billing_error')
  assert.equal(errorKind('Post "...": 503 Service Unavailable'), 'server_error')
  assert.equal(errorKind('Something else'), 'unknown')
})
