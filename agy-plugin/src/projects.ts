// Antigravity keeps each project in ~/.gemini/config/projects/<id>.json. A project can
// have several folders and no conversations yet.

import { randomUUID } from 'node:crypto'
import { mkdir, readFile, readdir, realpath, stat, writeFile } from 'node:fs/promises'
import { basename, isAbsolute, join, sep } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

interface Project {
  id: string
  projectResources?: {
    resources?: { folderUri?: string; gitFolder?: { folderUri?: string } }[]
  }
}

export class Projects {
  private readonly directory: string
  private readonly pending = new Map<string, Promise<string>>()

  constructor(directory: string) {
    this.directory = directory
  }

  /** Only a request to start a conversation may register a new folder. */
  async forFolder(cwd: string, known: ReadonlyMap<string, string>): Promise<string> {
    if (!isAbsolute(cwd) || !(await stat(cwd)).isDirectory()) throw new Error('Invalid working directory')
    const target = await realpath(cwd)
    const pending = this.pending.get(target)
    if (pending) return pending
    const work = this.findOrCreate(target, known)
    this.pending.set(target, work)
    try {
      return await work
    } finally {
      this.pending.delete(target)
    }
  }

  private async findOrCreate(target: string, known: ReadonlyMap<string, string>): Promise<string> {
    await mkdir(this.directory, { recursive: true })
    const roots = new Map(known)
    const folders: [string, string][] = []
    for (const file of await readdir(this.directory)) {
      if (!file.endsWith('.json')) continue
      let project: Project
      try {
        project = JSON.parse(await readFile(join(this.directory, file), 'utf8')) as Project
      } catch (error) {
        if (error instanceof SyntaxError || (error as { code?: string }).code === 'ENOENT') continue
        throw error
      }
      if (!project?.id || file !== `${project.id}.json`) continue
      const resources = project.projectResources?.resources
      if (!Array.isArray(resources)) continue
      // The project may have moved since the last conversation was opened.
      roots.delete(project.id)
      for (const resource of resources) {
        const uri = resource?.gitFolder?.folderUri ?? resource?.folderUri
        if (typeof uri !== 'string' || !uri.startsWith('file://')) continue
        try {
          folders.push([project.id, fileURLToPath(uri)])
        } catch {
          // A malformed URI doesn't invalidate the project's other folders.
        }
      }
    }

    let best: string | undefined
    let longest = 0
    for (const [id, folder] of [...folders, ...roots]) {
      const root = await realpath(folder).catch(() => undefined)
      if (!root) continue
      if (target === root) return id
      if (root.length > longest && target.startsWith(root + sep)) {
        best = id
        longest = root.length
      }
    }
    if (best) return best

    // A fresh id leaves any old project and its permission grants alone.
    const id = randomUUID()
    const project = {
      id,
      name: basename(target) || target,
      projectResources: { resources: [{ folderUri: pathToFileURL(target).href }] },
    }
    await writeFile(join(this.directory, `${id}.json`), JSON.stringify(project, null, 2) + '\n', {
      flag: 'wx',
      mode: 0o600,
    })
    return id
  }
}
