import assert from 'node:assert/strict'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync, spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

if (process.platform !== 'darwin') process.exit(0)

const helpBook = fileURLToPath(new URL('./help-book.mjs', import.meta.url))
const template = fileURLToPath(new URL('./Info.plist.in', import.meta.url))
const script = readFileSync(fileURLToPath(new URL('./build-macos.sh', import.meta.url)), 'utf8')

// The plist keys go in before the stable replace; the book after the resource sync.
const plistAt = script.indexOf('help-book.mjs" plist "$INFO_PLIST_TMP"')
assert.notEqual(plistAt, -1, 'build-macos.sh names the help book in the generated Info.plist')
assert.ok(plistAt < script.indexOf('replace_content_stable "$APP_BUNDLE/Contents/Info.plist"'))
assert.ok(script.indexOf('help-book.mjs" bundle') > script.indexOf('sync-resources.mjs" "${RESOURCE_SYNC_ARGS[@]}"'))

const dir = mkdtempSync(path.join(os.tmpdir(), 'gea-help-book-'))
try {
  const plist = path.join(dir, 'Info.plist')
  const app = path.join(dir, 'app')
  const resources = path.join(dir, 'Resources')
  mkdirSync(path.join(app, 'help'), { recursive: true })
  mkdirSync(resources)
  const json = (file) => JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', file], { encoding: 'utf8' }))
  const run = (...args) => spawnSync(process.execPath, [helpBook, ...args], { encoding: 'utf8' })
  const fresh = () => {
    execFileSync('sh', ['-c', `sed -e s/@APP_EXEC@/x/ -e s/@APP_ID@/demo/ -e "s/@APP_NAME@/Demo App/" "${template}" > "${plist}"`])
  }

  // No helpBook: nothing is added and no book is written.
  writeFileSync(path.join(app, 'macos.json'), JSON.stringify({ window: {} }))
  fresh()
  assert.equal(run('plist', plist, app).status, 0)
  assert.equal(json(plist).CFBundleHelpBookFolder, undefined)
  assert.equal(run('bundle', plist, app, resources).stdout, 'changed=0\n')
  assert.equal(existsSync(path.join(resources, 'Demo App.help')), false)

  // A helpBook folder becomes Resources/<App Name>.help with a search index.
  writeFileSync(path.join(app, 'macos.json'), JSON.stringify({ helpBook: 'help' }))
  writeFileSync(
    path.join(app, 'help', 'index.html'),
    '<html><head><meta name="AppleTitle" content="Demo App Help"><title>Demo</title></head><body><a name="start"></a><h1>Oscilloscope</h1><p>Trigger level.</p></body></html>',
  )
  fresh()
  assert.equal(run('plist', plist, app).status, 0)
  const info = json(plist)
  assert.equal(info.CFBundleHelpBookFolder, 'Demo App.help')
  assert.equal(info.CFBundleHelpBookName, 'com.gea.demo.help')

  const first = run('bundle', plist, app, resources)
  assert.equal(first.status, 0, first.stderr)
  assert.equal(first.stdout, 'changed=1\n')
  const book = path.join(resources, 'Demo App.help', 'Contents')
  const bookInfo = json(path.join(book, 'Info.plist'))
  assert.equal(bookInfo.CFBundleIdentifier, 'com.gea.demo.help', 'the book id is the one the app plist names')
  assert.equal(bookInfo.HPDBookAccessPath, 'index.html')
  assert.equal(bookInfo.HPDBookTitle, 'Demo App Help')
  assert.ok(existsSync(path.join(book, 'Resources', 'en.lproj', 'index.html')))
  assert.ok(existsSync(path.join(book, 'Resources', 'en.lproj', 'search.helpindex')), 'hiutil indexed the pages')

  // Unchanged pages leave the book alone; an edited page rebuilds it.
  assert.equal(run('bundle', plist, app, resources).stdout, 'changed=0\n')
  writeFileSync(path.join(app, 'help', 'more.html'), '<html><body><h1>More</h1></body></html>')
  assert.equal(run('bundle', plist, app, resources).stdout, 'changed=1\n')
  assert.ok(existsSync(path.join(book, 'Resources', 'en.lproj', 'more.html')))

  // Removing helpBook removes the book.
  writeFileSync(path.join(app, 'macos.json'), JSON.stringify({}))
  assert.equal(run('bundle', plist, app, resources).stdout, 'changed=1\n')
  assert.equal(existsSync(path.join(resources, 'Demo App.help')), false)

  // A helpBook folder without a start page is an error, not a silent empty book.
  writeFileSync(path.join(app, 'macos.json'), JSON.stringify({ helpBook: 'missing' }))
  const bad = run('plist', plist, app)
  assert.equal(bad.status, 1)
  assert.match(bad.stderr, /index\.html/)
  copyFileSync(template, plist)
} finally {
  rmSync(dir, { recursive: true, force: true })
}
console.log('macos.json helpBook passed')
