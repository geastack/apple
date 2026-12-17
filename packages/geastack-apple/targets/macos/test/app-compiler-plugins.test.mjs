// The app's own compiler plugins (gea.compilerPlugins) reach the compiler
// through app-compiler-plugins.mjs on macOS, iOS, tvOS and watchOS. It must
// refuse every entry that is not a file inside the app, including the blank
// entry the CLI leaves where it rejected one, which would otherwise resolve to
// the app's own folder. The build scripts must use it, and load plugins in the
// same order, so a later one wins a host-function collision the same way on
// every Apple target.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import test from 'node:test'

import { appCompilerPlugins } from '../app-compiler-plugins.mjs'

const here = path.dirname(fileURLToPath(import.meta.url))
const validator = path.join(here, '..', 'app-compiler-plugins.mjs')
const targets = path.join(here, '..', '..')

const withApp = (run) => {
  const root = realpathSync(mkdtempSync(path.join(tmpdir(), 'gea-app-plugins-')))
  try {
    mkdirSync(path.join(root, 'native'))
    writeFileSync(path.join(root, 'native', 'plugin.mjs'), 'export default {}\n')
    writeFileSync(path.join(root, 'native', 'other plugin.mjs'), 'export default {}\n')
    run(root)
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}

test('accepts files inside the app, in order, once each', () => {
  withApp((root) => {
    symlinkSync(path.join(root, 'native', 'plugin.mjs'), path.join(root, 'alias.mjs'))
    const { paths } = appCompilerPlugins({
      root,
      compilerPlugins: ['native/other plugin.mjs', 'native/plugin.mjs', 'alias.mjs', 'native/plugin.mjs'],
    })
    assert.deepEqual(
      paths.map((file) => path.relative(root, file).replaceAll(path.sep, '/')),
      ['native/other plugin.mjs', 'native/plugin.mjs'],
    )
  })
})

test('an app with no plugins yields none', () => {
  withApp((root) => {
    assert.deepEqual(appCompilerPlugins({ root }).paths, [])
    assert.deepEqual(appCompilerPlugins({ root, compilerPlugins: [] }).paths, [])
  })
})

test('refuses entries that are not files inside the app', () => {
  withApp((root) => {
    for (const entry of ['', '/etc/hosts', '../plugin.mjs', 'native/../../plugin.mjs', 'native/plu\ngin.mjs', 'native', 'missing.mjs', 3]) {
      assert.throws(() => appCompilerPlugins({ root, compilerPlugins: [entry] }), undefined, JSON.stringify(entry))
    }
    assert.throws(() => appCompilerPlugins({ root, compilerPlugins: [''] }), /not a path inside the app/)
    assert.throws(() => appCompilerPlugins({ root, compilerPlugins: 'native/plugin.mjs' }))
    assert.throws(() => appCompilerPlugins({ root: 'relative', compilerPlugins: [] }))
  })
})

test('--lines prints the paths one per line; a refused entry exits non-zero', () => {
  withApp((root) => {
    const run = (app, ...flags) => spawnSync(process.execPath, [validator, JSON.stringify(app), ...flags], { encoding: 'utf8' })
    const lines = run({ root, compilerPlugins: ['native/plugin.mjs', 'native/other plugin.mjs'] }, '--lines')
    assert.equal(lines.status, 0, lines.stderr)
    assert.deepEqual(
      lines.stdout.split('\n').filter(Boolean).map((file) => path.basename(file)),
      ['plugin.mjs', 'other plugin.mjs'],
    )
    const json = run({ root, compilerPlugins: ['native/plugin.mjs'] })
    assert.equal(json.status, 0, json.stderr)
    assert.equal(JSON.parse(json.stdout).paths.length, 1)
    assert.match(JSON.parse(json.stdout).fingerprint, /^[0-9a-f]{64}$/)
    const refused = run({ root, compilerPlugins: [''] }, '--lines')
    assert.notEqual(refused.status, 0)
    assert.equal(refused.stdout, '')
  })
})

test('iOS, tvOS and watchOS builds load app plugins through the validator, in one order', () => {
  for (const script of ['ios/build-ios.sh', 'watchos/build-watchos.sh']) {
    const text = readFileSync(path.join(targets, script), 'utf8')
    const dependencies = text.indexOf('GEA_EXTRA_GEATSC_PLUGINS//')
    const declared = text.indexOf('targets/macos/app-compiler-plugins.mjs')
    const perTarget = text.indexOf('geatsc-native-plugin.mjs"', declared)
    assert.ok(dependencies > 0, `${script} loads the plugins of the app's packages`)
    assert.ok(declared > dependencies, `${script} loads gea.compilerPlugins after the packages' plugins`)
    assert.ok(perTarget > declared, `${script} loads the per-target plugin last`)
    assert.match(text, /app-compiler-plugins\.mjs" "\$[A-Za-z_]+" --lines\)" \|\| (exit|return) 1/, `${script} stops when the validator refuses`)
    assert.doesNotMatch(text, /for \(const plugin of app\.compilerPlugins/, `${script} resolves no compilerPlugins entry by itself`)
  }
})
