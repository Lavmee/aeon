// DSH's models as the apps' menus take them, and the selection a session moves to.

import assert from 'node:assert/strict'
import { test } from 'node:test'

import { modelsOf, parseModel, presetTitle, selectionOf, shortName } from '../src/catalog.ts'
import { CATALOG } from './fakes.ts'

test("the default stands for the catalog's, and other providers' models go under More", () => {
  const models = modelsOf(CATALOG)
  assert.deepEqual(
    models.map(m => [m.value, m.is_default ?? false, m.more ?? false, m.resolved_model]),
    [
      ['deepseek-official/deepseek-flash', true, false, 'deepseek-official/deepseek-flash'],
      ['deepseek-official/deepseek-v4-pro', false, false, 'deepseek-official/deepseek-v4-pro'],
      ['deepseek-official/deepseek-flash', false, false, 'deepseek-official/deepseek-flash'],
      ['local/qwen', false, true, 'local/qwen'],
    ],
    'the apps name the default by the model it resolves to, listed with the others',
  )
  assert.deepEqual(models[1]?.effort_levels, ['off', 'high', 'max'], "DSH's efforts, least first")
  assert.equal(models[1]?.default_effort, 'high')
})

test("a chip names a model without its maker's name, which its provider's begins with", () => {
  assert.deepEqual(
    modelsOf(CATALOG).map(m => m.short_name),
    ['V4.1-Flash', 'V4-Pro', 'V4.1-Flash', undefined],
    'the default too, as the model it stands for; a model of another maker keeps its name',
  )
  assert.equal(shortName('DeepSeek-V4-Pro', 'DeepSeek Account'), 'V4-Pro')
  assert.equal(shortName('DeepSeek-V4-Pro', 'OpenRouter'), undefined, 'another provider names its maker')
  assert.equal(shortName('DeepSeek-', 'DeepSeek'), undefined, 'nothing is left')
  assert.equal(shortName('Qwen', 'Local'), undefined)
})

test('a model value is its provider and id, split at the first slash', () => {
  assert.deepEqual(parseModel('pi/openrouter/model'), { provider: 'pi', model: 'openrouter/model' })
  assert.equal(parseModel('nomodel'), undefined)
  assert.equal(parseModel('/x'), undefined)
})

test('a new model keeps the effort it takes, and only an effort the model has is taken', () => {
  const current = { provider: 'deepseek-official', model: 'deepseek-v4-pro', reasoningEffort: 'max' }
  assert.deepEqual(selectionOf(CATALOG, current, undefined, 'off'), { ...current, reasoningEffort: 'off' })
  assert.deepEqual(
    selectionOf(CATALOG, current, 'deepseek-official/deepseek-flash', undefined),
    { provider: 'deepseek-official', model: 'deepseek-flash' },
    "a model without efforts runs at its own",
  )
  assert.throws(() => selectionOf(CATALOG, current, undefined, 'xhigh'))
  assert.throws(() => selectionOf(CATALOG, current, 'local/gone', undefined))
  assert.throws(() => selectionOf(CATALOG, undefined, undefined, 'high'), undefined, 'an effort alone needs a model')
})

test("a preset is titled as DSH's window titles it", () => {
  assert.equal(presetTitle('workspace-write', 'workspace-write'), 'Workspace Write', 'a built-in preset by its product words')
  assert.equal(presetTitle('danger-full-access', 'Full access'), 'Full access')
  assert.equal(presetTitle('workspace-write', 'Team default'), 'Team default', "a profile's own name stays")
  assert.equal(presetTitle('ci-only', 'ci-only'), 'Ci Only', 'a kebab-case key in title case')
})
