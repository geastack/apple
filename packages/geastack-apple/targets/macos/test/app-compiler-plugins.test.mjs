// The app's own compiler plugins (gea.compilerPlugins) reach the compiler
// through app-compiler-plugins.mjs on macOS, iOS, tvOS and watchOS. It must
// refuse every entry that does not lead to a file inside the app, including
// the blank entry the CLI leaves where it rejected one (which would otherwise
// resolve to the app's own folder) and a symlink out of the app. It must also
// work when reached through a symlink, as from an app whose
// node_modules/@geastack/apple is one. The iOS/tvOS and watchOS build scripts
// must use it, and load plugins in one order, so a later one wins a
// host-function mapping the same way on every Apple target.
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

// <base>/app is the app; <base>/outside.mjs and <base>/plugin.mjs are real
// files outside it, so a refusal of a path outside the app cannot pass merely
// because nothing exists there.
const withApp = (run) => {
  const base = realpathSync(mkdtempSync(path.join(tmpdir(), 'gea-app-plugins-')))
  const root = path.join(base, 'app')
  try {
    mkdirSync(path.join(root, 'native'), { recursive: true })
    for (const file of ['app/native/plugin.mjs', 'app/native/other plugin.mjs', 'outside.mjs', 'plugin.mjs']) {
      writeFileSync(path.join(base, file), 'export default {}\n')
    }
    run(root, base)
  } finally {
    rmSync(base, { recursive: true, force: true })
  }
}

const command = (script, app, ...flags) =>
  spawnSync(process.execPath, [script, JSON.stringify(app), ...flags], { encoding: 'utf8' })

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

test('refuses each kind of entry for its own reason', () => {
  withApp((root, base) => {
    symlinkSync(path.join(base, 'outside.mjs'), path.join(root, 'native', 'link.mjs'))
    symlinkSync(base, path.join(root, 'up'))
    const refused = [
      ['', /Invalid gea\.compilerPlugins entry: one is not a path inside the app \(absolute/],
      [path.join(base, 'outside.mjs'), /Invalid .*\(not a path inside the app\)/],
      ['../plugin.mjs', /Invalid .*\(not a path inside the app\)/],
      ['native/../../plugin.mjs', /Invalid .*\(not a path inside the app\)/],
      ['native/plugin.mjs\n', /Invalid .*\(holds a control character\)/],
      ['native/link.mjs', /Invalid .*\(leads outside the app, to /],
      ['up/outside.mjs', /Invalid .*\(leads outside the app, to /],
      ['native', /Invalid .*\(not a file\)/],
      ['missing.mjs', /ENOENT/],
      [3, /Invalid .*\(not a string\)/],
    ]
    for (const [entry, message] of refused) {
      assert.throws(() => appCompilerPlugins({ root, compilerPlugins: [entry] }), message, JSON.stringify(entry))
    }
    assert.throws(() => appCompilerPlugins({ root, compilerPlugins: 'native/plugin.mjs' }), /Invalid app compilerPlugins/)
    assert.throws(() => appCompilerPlugins({ root: 'relative', compilerPlugins: [] }), /Missing absolute app root/)
  })
})

test('refuses a file whose real path holds a control character', (t) => {
  withApp((root) => {
    const odd = path.join(root, 'native', 'odd\nname.mjs')
    try {
      writeFileSync(odd, 'export default {}\n')
    } catch {
      t.skip('this filesystem refuses a line break in a file name')
      return
    }
    symlinkSync(odd, path.join(root, 'native', 'plain.mjs'))
    assert.throws(() => appCompilerPlugins({ root, compilerPlugins: ['native/plain.mjs'] }), /Invalid .*\(leads to a path holding a control character\)/)
  })
})

test('--lines prints the paths one per line; a refused entry exits non-zero with only a message', () => {
  withApp((root) => {
    const lines = command(validator, { root, compilerPlugins: ['native/plugin.mjs', 'native/other plugin.mjs'] }, '--lines')
    assert.equal(lines.status, 0, lines.stderr)
    assert.deepEqual(
      lines.stdout.split('\n').filter(Boolean).map((file) => path.basename(file)),
      ['plugin.mjs', 'other plugin.mjs'],
    )
    const json = command(validator, { root, compilerPlugins: ['native/plugin.mjs'] })
    assert.equal(json.status, 0, json.stderr)
    assert.equal(JSON.parse(json.stdout).paths.length, 1)
    assert.match(JSON.parse(json.stdout).fingerprint, /^[0-9a-f]{64}$/)
    const refused = command(validator, { root, compilerPlugins: [''] }, '--lines')
    assert.equal(refused.status, 1)
    assert.equal(refused.stdout, '')
    assert.match(refused.stderr, /^app compiler plugins: Invalid gea\.compilerPlugins entry: one is not a path inside the app/)
    assert.doesNotMatch(refused.stderr, /\n\s+at /, 'no stack trace')
  })
})

test('runs as a command when reached through a symlink', () => {
  withApp((root, base) => {
    // The way a build script reaches it from an app whose
    // node_modules/@geastack/apple links to the package.
    const linkedTargets = path.join(base, 'linked-targets')
    symlinkSync(targets, linkedTargets)
    const linked = path.join(linkedTargets, 'macos', 'app-compiler-plugins.mjs')
    const lines = command(linked, { root, compilerPlugins: ['native/plugin.mjs'] }, '--lines')
    assert.equal(lines.status, 0, lines.stderr)
    assert.deepEqual(lines.stdout.split('\n').filter(Boolean), [path.join(root, 'native', 'plugin.mjs')])
    const json = command(linked, { root, compilerPlugins: ['native/plugin.mjs'] })
    assert.equal(JSON.parse(json.stdout).paths.length, 1)
    const refused = command(linked, { root, compilerPlugins: [''] }, '--lines')
    assert.equal(refused.status, 1)
  })
})

test('importing it runs nothing', () => {
  const imported = spawnSync(
    process.execPath,
    ['--input-type=module', '-e', `await import(${JSON.stringify(validator)}); process.stdout.write('done')`],
    { encoding: 'utf8' },
  )
  assert.equal(imported.status, 0, imported.stderr)
  assert.equal(imported.stdout, 'done')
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
