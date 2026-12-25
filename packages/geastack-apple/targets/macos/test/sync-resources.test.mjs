import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const script = fileURLToPath(new URL('../sync-resources.mjs', import.meta.url))

function fixture() {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'gea-macos-resources-')))
  const write = (file, contents = '') => {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true })
    fs.writeFileSync(path.join(root, file), contents)
    return path.join(root, file)
  }
  const resources = path.join(root, 'Resources')
  const sync = (...args) => execFileSync(process.execPath, [script, '--resources-dir', resources,
    '--manifest', path.join(root, 'build/owned.json'), '--app-dir', path.join(root, 'app'), ...args], { encoding: 'utf8' }).trim()
  const read = (file) => fs.readFileSync(path.join(resources, file), 'utf8')
  const list = (dir) => fs.existsSync(path.join(resources, dir)) ? fs.readdirSync(path.join(resources, dir)).sort() : []
  return { root, write, sync, read, list }
}

test('a family is drawn with its Latin files, the regular one first, and every face is bundled', () => {
  const { root, write, sync, read, list } = fixture()
  try {
    for (const name of ['Sora-Bold', 'Sora-Greek', 'Sora-Italic', 'Sora-Regular']) write(`app/fonts/${name}.ttf`, name)
    write('app/fonts/Sora-Regular.woff2', 'web')
    write('app/fonts/OFL.txt', 'license')
    write('app/app.css', [
      "@font-face { font-family: 'Sora'; font-weight: 700; src: url('fonts/Sora-Bold.ttf'); }",
      "@font-face { font-family: 'Sora'; font-style: italic; src: url('fonts/Sora-Italic.ttf'); }",
      "@font-face { font-family: 'Sora'; src: url('fonts/Sora-Greek.ttf'); unicode-range: U+0370-03FF; }",
      "@font-face { font-family: 'Sora'; src: url('fonts/Sora-Regular.woff2') format('woff2'), url('fonts/Sora-Regular.ttf') format('truetype'); }",
    ].join('\n'))
    assert.equal(sync(), 'changed=1')
    assert.deepEqual(JSON.parse(read('font-aliases.json')), { sora: ['Sora-Regular.ttf', 'Sora-Bold.ttf'] })
    assert.deepEqual(list('Fonts'), ['Sora-Bold.ttf', 'Sora-Greek.ttf', 'Sora-Italic.ttf', 'Sora-Regular.ttf'])
    assert.deepEqual(list('FontLicenses'), ['Sora-Bold.ttf.license.txt', 'Sora-Greek.ttf.license.txt', 'Sora-Italic.ttf.license.txt', 'Sora-Regular.ttf.license.txt'])
    assert.equal(sync(), 'changed=0')
    write('app/app.css', '')
    assert.equal(sync(), 'changed=1')
    assert.deepEqual([...list('Fonts'), ...list('FontLicenses')], [])
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

test('fonts reached through @import and two fonts of one file name are both there', () => {
  const { root, write, sync, read, list } = fixture()
  try {
    write('app/fonts/Regular.ttf', 'own')
    write('app/app.css', "@font-face { font-family: 'Own'; src: url('fonts/Regular.ttf'); }")
    write('ui/fonts/Regular.ttf', 'brand')
    write('ui/faces.css', "@font-face { font-family: 'Brand'; src: url('fonts/Regular.ttf'); }")
    const index = write('ui/index.css', "@import './faces.css';")
    const graph = write('build/graph.json', JSON.stringify({ modules: [{ file: index, id: index, imports: [] }] }))
    assert.equal(sync('--module-graph', graph), 'changed=1')
    const aliases = JSON.parse(read('font-aliases.json'))
    assert.equal(list('Fonts').length, 2)
    assert.equal(read(`Fonts/${aliases.own}`), 'own')
    assert.equal(read(`Fonts/${aliases.brand}`), 'brand')
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})
