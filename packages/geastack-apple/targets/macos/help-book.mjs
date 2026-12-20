#!/usr/bin/env node
// An app's Apple Help Book. macos.json's `helpBook` names a folder of HTML
// pages in the app (index.html is the start page). The build packs it as
// Contents/Resources/<App Name>.help with a Spotlight search index, and names
// it in the app's Info.plist, so the Help menu's search field finds its pages
// and MenuBar.showHelp() opens them in Help Viewer.
//
//   node help-book.mjs plist  <Info.plist> <appDir>
//     adds CFBundleHelpBookFolder / CFBundleHelpBookName to the app's plist
//   node help-book.mjs bundle <Info.plist> <appDir> <Resources dir>
//     writes <Resources>/<App Name>.help; prints changed=0|1
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

const [mode, plist, appDir, resourcesDir] = process.argv.slice(2)
const usage = 'usage: help-book.mjs plist <Info.plist> <appDir> | bundle <Info.plist> <appDir> <Resources dir>'
if (!plist || !appDir || (mode !== 'plist' && mode !== 'bundle') || (mode === 'bundle' && !resourcesDir)) {
  console.error(usage)
  process.exit(2)
}

function fail(message) {
  console.error(`help-book: ${message}`)
  process.exit(1)
}

/** The help folder macos.json names, or null when the app has no help book. */
function helpSource() {
  const config = path.join(appDir, 'macos.json')
  if (!fs.existsSync(config)) return null
  const folder = JSON.parse(fs.readFileSync(config, 'utf8'))?.helpBook
  if (folder === undefined) return null
  if (typeof folder !== 'string' || !folder) fail(`${config}: helpBook must be a folder name`)
  const dir = path.resolve(appDir, folder)
  if (!fs.existsSync(path.join(dir, 'index.html'))) fail(`${dir} has no index.html`)
  return dir
}

function plistValue(key) {
  return execFileSync('plutil', ['-extract', key, 'raw', '-o', '-', plist], { encoding: 'utf8' }).trim()
}

const source = helpSource()
const appName = plistValue('CFBundleName')
const folder = `${appName}.help`
const bookId = `${plistValue('CFBundleIdentifier')}.help`

if (mode === 'plist') {
  if (source) {
    for (const [key, value] of [
      ['CFBundleHelpBookFolder', folder],
      ['CFBundleHelpBookName', bookId],
    ]) {
      execFileSync('plutil', ['-replace', key, '-string', value, plist])
    }
  }
  process.exit(0)
}

const book = path.join(resourcesDir, folder)
if (!source) {
  const had = fs.existsSync(book)
  fs.rmSync(book, { recursive: true, force: true })
  process.stdout.write(had ? 'changed=1\n' : 'changed=0\n')
  process.exit(0)
}

// The book is rebuilt beside the bundle and swapped in only when its pages
// changed, so an unchanged book leaves the bundle (and its signature) alone.
const staged = `${book}.tmp.${process.pid}`
fs.rmSync(staged, { recursive: true, force: true })
const pages = path.join(staged, 'Contents', 'Resources', 'en.lproj')
fs.mkdirSync(pages, { recursive: true })
fs.cpSync(source, pages, { recursive: true })

const info = {
  CFBundleDevelopmentRegion: 'en',
  CFBundleIdentifier: bookId,
  CFBundleInfoDictionaryVersion: '6.0',
  CFBundleName: `${appName} Help`,
  CFBundlePackageType: 'BNDL',
  CFBundleShortVersionString: plistValue('CFBundleShortVersionString'),
  CFBundleSignature: 'hbwr',
  CFBundleVersion: plistValue('CFBundleVersion'),
  HPDBookAccessPath: 'index.html',
  HPDBookIndexPath: 'search.helpindex',
  HPDBookTitle: `${appName} Help`,
  HPDBookType: '3',
}
const infoPath = path.join(staged, 'Contents', 'Info.plist')
fs.writeFileSync(infoPath, JSON.stringify(info))
execFileSync('plutil', ['-convert', 'xml1', infoPath])

/** Every file of a tree, relative path -> bytes, for comparing two books. */
function snapshot(root) {
  const files = new Map()
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) walk(full)
      else if (entry.name !== 'search.helpindex') files.set(path.relative(root, full), fs.readFileSync(full))
    }
  }
  if (fs.existsSync(root)) walk(root)
  return files
}

const before = snapshot(book)
const after = snapshot(staged)
const same = before.size === after.size && [...after].every(([file, bytes]) => before.get(file)?.equals(bytes))
if (same) {
  fs.rmSync(staged, { recursive: true, force: true })
  process.stdout.write('changed=0\n')
  process.exit(0)
}

// The Spotlight index the Help menu's search field reads (macOS 10.13+).
execFileSync('hiutil', ['-I', 'corespotlight', '-Caf', path.join(pages, 'search.helpindex'), pages], {
  stdio: ['ignore', 'ignore', 'inherit'],
})
fs.rmSync(book, { recursive: true, force: true })
fs.renameSync(staged, book)
process.stdout.write('changed=1\n')
