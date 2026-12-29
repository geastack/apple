#!/usr/bin/env node
// sync-resources.mjs font aliases: a family declared once per weight keeps
// every face under its alias (the macOS font registry picks the closest
// weight), and a single-face family stays a plain filename, the format older
// runtimes read.

import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const syncScript = path.join(here, 'sync-resources.mjs')
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'gea-macos-fonts-'))

function sync(args) {
  const result = spawnSync(process.execPath, [syncScript, ...args], { encoding: 'utf8' })
  assert.equal(result.status, 0, result.stderr)
  return result.stdout
}

try {
  const appDir = path.join(root, 'app')
  const resourcesDir = path.join(root, 'Resources')
  fs.mkdirSync(path.join(appDir, 'fonts'), { recursive: true })
  fs.writeFileSync(path.join(appDir, 'fonts', 'Sans.ttf'), 'sans')
  fs.writeFileSync(path.join(appDir, 'fonts', 'Mono-OFL.txt'), 'mono license')
  fs.writeFileSync(path.join(appDir, 'fonts', 'Mono-Regular.ttf'), 'regular')
  fs.writeFileSync(path.join(appDir, 'fonts', 'Mono-Bold.ttf'), 'bold')
  fs.writeFileSync(
    path.join(appDir, 'style.css'),
    '@font-face { font-family: "Sans"; src: url("./fonts/Sans.ttf"); }\n' +
      "@font-face { font-family: 'Mono'; font-weight: 400; src: url('./fonts/Mono-Regular.ttf'); }\n" +
      "@font-face { font-family: 'Mono'; font-weight: 700; src: url('./fonts/Mono-Bold.ttf'); }\n" +
      // A repeated rule for a face already listed adds nothing.
      "@font-face { font-family: 'Mono'; src: url('./fonts/Mono-Regular.ttf'); }\n",
  )
  const staged = path.join(root, 'staged')
  fs.mkdirSync(staged)
  fs.writeFileSync(path.join(staged, 'Mono-Regular.ttf'), 'regular')
  fs.writeFileSync(path.join(staged, 'style.css'), "@font-face { font-family: 'Mono'; src: url('./Mono-Regular.ttf'); }")
  const args = ['--app-dir', staged, '--resources-dir', resourcesDir, '--manifest', path.join(root, 'build', 'resources.json'), '--app-dir', appDir]

  assert.match(sync(args), /changed=1/)
  const aliases = JSON.parse(fs.readFileSync(path.join(resourcesDir, 'font-aliases.json'), 'utf8'))
  assert.equal(fs.readFileSync(path.join(resourcesDir, 'FontLicenses', 'Mono-Regular.ttf.license.txt'), 'utf8'), 'mono license')
  assert.equal(fs.existsSync(path.join(resourcesDir, 'FontLicenses', 'Sans.ttf.license.txt')), false)
  assert.deepEqual(aliases, { sans: 'Sans.ttf', mono: ['Mono-Regular.ttf', 'Mono-Bold.ttf'] })
  for (const [file, bytes] of [['Sans.ttf', 'sans'], ['Mono-Regular.ttf', 'regular'], ['Mono-Bold.ttf', 'bold']]) {
    assert.equal(fs.readFileSync(path.join(resourcesDir, 'Fonts', file), 'utf8'), bytes, `${file} is bundled`)
  }
  assert.match(sync(args), /changed=0/, 'an unchanged stylesheet changes nothing')

  // Dropping a weight drops its face from the bundle and from the alias.
  fs.writeFileSync(
    path.join(appDir, 'style.css'),
    "@font-face { font-family: 'Mono'; font-weight: 400; src: url('./fonts/Mono-Regular.ttf'); }\n",
  )
  assert.match(sync(args), /changed=1/)
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(resourcesDir, 'font-aliases.json'), 'utf8')), { mono: 'Mono-Regular.ttf' })
  assert.equal(fs.existsSync(path.join(resourcesDir, 'Fonts', 'Mono-Bold.ttf')), false)
} finally {
  fs.rmSync(root, { recursive: true, force: true })
}

console.log('macOS font alias sync tests passed')
