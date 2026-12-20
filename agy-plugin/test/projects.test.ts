import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { realpath } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { pathToFileURL } from 'node:url'

import { Projects } from '../src/projects.ts'

test('a moved folder gets one new project without inheriting the old permission grants', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'aeon-projects-'))
  try {
    const registry = join(dir, 'projects')
    const target = join(dir, 'new', 'demo #1')
    const old = join(dir, 'old', 'demo #1')
    mkdirSync(registry, { recursive: true })
    mkdirSync(target, { recursive: true })
    const original = JSON.stringify({
      id: 'old',
      name: 'demo #1',
      projectResources: { resources: [{ gitFolder: { folderUri: pathToFileURL(old).href } }] },
      permissionGrants: { example: true },
    })
    writeFileSync(join(registry, 'old.json'), original)
    const projects = new Projects(registry)
    const known = new Map([['old', old]])
    const alias = join(dir, 'alias')
    symlinkSync(target, alias)
    const [id, other] = await Promise.all([projects.forFolder(target, known), projects.forFolder(alias, known)])
    assert.equal(id, other)
    assert.equal(await new Projects(registry).forFolder(target, known), id)
    assert.equal(readFileSync(join(registry, 'old.json'), 'utf8'), original)
    assert.deepEqual(JSON.parse(readFileSync(join(registry, id + '.json'), 'utf8')), {
      id,
      name: 'demo #1',
      projectResources: { resources: [{ folderUri: pathToFileURL(await realpath(target)).href }] },
    })
    await assert.rejects(projects.forFolder(old, known))
    await assert.rejects(projects.forFolder(join(registry, 'old.json'), known))
    assert.equal(readdirSync(registry).length, 2)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('the closest project wins even without a session, including the second root of a project', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'aeon-projects-'))
  try {
    const registry = join(dir, 'projects')
    const root = join(dir, 'demo')
    const nested = join(root, 'app')
    const sibling = join(root, 'apple')
    mkdirSync(registry, { recursive: true })
    mkdirSync(join(nested, 'src'), { recursive: true })
    mkdirSync(sibling, { recursive: true })
    const known = new Map([['parent', root]])
    const projects = new Projects(registry)
    assert.equal(await projects.forFolder(nested, known), 'parent')
    writeFileSync(join(registry, 'broken.json'), '{')
    writeFileSync(join(registry, 'nested.json'), JSON.stringify({
      id: 'nested',
      projectResources: { resources: [
        { folderUri: pathToFileURL(join(dir, 'missing')).href },
        { gitFolder: { folderUri: pathToFileURL(nested).href } },
      ] },
    }))
    assert.equal(await projects.forFolder(join(nested, 'src'), known), 'nested')
    assert.equal(await projects.forFolder(sibling, known), 'parent')
    assert.equal(readdirSync(registry).length, 2)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
