import assert from 'node:assert/strict'
import { test } from 'node:test'

import { agentInfo, fallbackModels, parseModels, resolveModelId, splitModelId, windowForModel } from '../src/catalog.ts'

test('agentInfo describes Antigravity with workspaces and no modes', () => {
  assert.deepEqual(agentInfo(), {
    id: 'antigravity',
    name: 'Antigravity',
    short: 'AGY',
    modes: [],
    workspaces: true,
  })
})

test('parseModels groups effort variants, marks Claude under more, and adds Default first', () => {
  const sample = `
gemini-4-neon-high        Gemini 4 Neon (High)
gemini-4-neon-xhigh       Gemini 4 Neon (XHigh)
gemini-4-neon-medium      Gemini 4 Neon (Medium)
gemini-4-neon-low         Gemini 4 Neon (Low)
gemini-4-carbon-medium    Gemini 4 Carbon (Medium)
claude-opus-5-5-high      Claude Opus 5.5 (High)
claude-opus-5-5-low       Claude Opus 5.5 (Low)
`
  const models = parseModels(sample)
  assert.equal(models[0]?.value, 'default')
  assert.equal(models[0]?.is_default, true)
  assert.equal(models[0]?.resolved_model, 'gemini-4-neon')

  const neon = models.find(m => m.value === 'gemini-4-neon')
  assert.deepEqual(neon, {
    value: 'gemini-4-neon',
    display_name: 'Gemini 4 Neon',
    short_name: '4 Neon',
    description: 'Google',
    effort_levels: ['low', 'medium', 'high', 'xhigh'],
    default_effort: 'high',
  })

  const opus = models.find(m => m.value === 'claude-opus-5-5')
  assert.deepEqual(opus, {
    value: 'claude-opus-5-5',
    more: true,
    display_name: 'Claude Opus 5.5',
    short_name: 'Opus 5.5',
    description: 'Anthropic',
    effort_levels: ['low', 'high'],
    default_effort: 'high',
  })
})

test('parseModels falls back when output is empty', () => {
  assert.deepEqual(parseModels(''), fallbackModels())
})

test('splitModelId and resolveModelId map between base/effort and Antigravity model IDs', () => {
  const models = parseModels(`
gemini-4-neon-high  Gemini 4 Neon (High)
gemini-4-neon-low   Gemini 4 Neon (Low)
`)
  assert.deepEqual(splitModelId('gemini-4-neon-high'), { model: 'gemini-4-neon', effort: 'high' })
  assert.deepEqual(splitModelId('flash'), { model: 'flash' })
  assert.equal(resolveModelId(models, 'gemini-4-neon', undefined), 'gemini-4-neon-high')
  assert.equal(resolveModelId(models, 'gemini-4-neon', 'low'), 'gemini-4-neon-low')
  assert.equal(resolveModelId(models, 'default', undefined), 'gemini-4-neon-high')
  assert.equal(resolveModelId(models, undefined, undefined), undefined)
})

test('windowForModel returns 200k for Claude and 1M for Gemini', () => {
  assert.equal(windowForModel('claude-opus-5-5-high'), 200_000)
  assert.equal(windowForModel('gemini-4-neon-high'), 1_000_000)
  assert.equal(windowForModel(undefined), 1_000_000)
})
