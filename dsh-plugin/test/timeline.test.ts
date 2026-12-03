// DSH's events as the timeline has them, against golden records: `fixtures/<name>.events.json`
// gives a session's events, `<name>.records.json` what the daemon must get. The daemon's own test
// (`agent_host_fixtures` in `proto`) reads the same records as its types, so a field this side
// writes that the other doesn't know fails there. `UPDATE=1 node --test` writes the records anew.

import assert from 'node:assert/strict'
import { readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { test } from 'node:test'

import type { SessionEvent } from '../src/dsh.ts'
import { Translator, errorKind, imagesOf } from '../src/timeline.ts'

const fixtures = new URL('./fixtures/', import.meta.url)

for (const file of readdirSync(fixtures).filter(f => f.endsWith('.events.json'))) {
  test(`${file} reads as its golden records`, () => {
    const { cwd, events } = JSON.parse(readFileSync(new URL(file, fixtures), 'utf8'))
    const translator = new Translator(cwd)
    const records = (events as SessionEvent[]).map(event => translator.record(event))
    const golden = new URL(file.replace('.events.json', '.records.json'), fixtures)
    if (process.env.UPDATE) writeFileSync(golden, `${JSON.stringify(records, null, 2)}\n`)
    assert.deepEqual(records, JSON.parse(readFileSync(golden, 'utf8')))
  })
}

test('every event has a record, numbered as the log', () => {
  const { events } = JSON.parse(readFileSync(new URL('turn.events.json', fixtures), 'utf8'))
  const translator = new Translator()
  const lines = (events as SessionEvent[]).map(event => translator.record(event).line)
  assert.deepEqual(lines, [...lines.keys()], 'a page of history and a client cache count on gap-free lines')
})

test('a result whose call came before the page reads as plain output', () => {
  const translator = new Translator()
  const record = translator.record({
    type: 'tool/result',
    seq: 9,
    time: 0,
    data: { message: { toolCallId: 'early', content: [{ type: 'text', text: 'started background job j-1' }] } },
  })
  assert.deepEqual(record.items, [{ type: 'result', call: 'early', output: 'started background job j-1' }])
})

test('a picture asked for by number is the one the record numbered so', () => {
  const event: SessionEvent = {
    type: 'tool/ptc-dispatch',
    seq: 3,
    time: 0,
    data: {
      subCallId: 's',
      content: [
        { type: 'image', attachment: { attachmentId: 'first', mediaType: 'image/png', bytes: 1, width: 1, height: 1 } },
        { type: 'text', text: 'between' },
        { type: 'image', attachment: { attachmentId: 'second', mediaType: 'image/png', bytes: 1, width: 2, height: 2 } },
      ],
    },
  }
  const [item] = new Translator().record(event).items ?? []
  assert.ok(item?.type === 'result')
  assert.deepEqual(
    item.pictures?.map(p => imagesOf(event)[p.index]?.attachmentId),
    ['first', 'second'],
  )
})

test("an error's kind is the apps' name for it", () => {
  assert.equal(errorKind('RATE_LIMIT'), 'rate_limit')
  assert.equal(errorKind('ACCOUNT_SIGN_IN_REQUIRED'), 'authentication_failed')
  assert.equal(errorKind('QUOTA'), 'billing_error')
  assert.equal(errorKind('HTTP_502'), 'server_error')
  assert.equal(errorKind('HTTP_404'), 'unknown', 'only a server failure is a server error')
  assert.equal(errorKind(undefined), 'unknown')
})
