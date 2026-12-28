#!/usr/bin/env node

import fs from 'node:fs'
import path from 'node:path'
import { collectFontFaces } from '../shared/font-faces.mjs'
import { windowConfigText } from './window-config.mjs'

const args = process.argv.slice(2)

function values(name) {
  const out = []
  const prefix = `${name}=`
  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index] ?? ''
    if (arg === name) out.push(args[index + 1] || '')
    else if (arg.startsWith(prefix)) out.push(arg.slice(prefix.length))
  }
  return out.filter(Boolean)
}

function value(name) {
  return values(name).at(-1) || ''
}

function fail(message) {
  process.stderr.write(`${message}\n`)
  process.exit(1)
}

const resourcesDir = path.resolve(value('--resources-dir') || '')
const manifestPath = path.resolve(value('--manifest') || '')
const configDir = value('--config-dir') ? path.resolve(value('--config-dir')) : ''
// The last one is the app's own.
const appDirs = values('--app-dir').map((item) => path.resolve(item))
const sharedCssDirs = values('--shared-css-dir').map((item) => path.resolve(item))

if (!value('--resources-dir') || !value('--manifest')) {
  fail('usage: sync-resources.mjs --resources-dir <dir> --manifest <file> [--config-dir <dir>] [--app-dir <dir> ...] [--shared-css-dir <dir> ...] [--module-graph <gea-module-graph.json>] [--gea-core <dir>]')
}

fs.mkdirSync(resourcesDir, { recursive: true })

let changed = false

function sameFileContent(source, destination) {
  if (!fs.existsSync(destination)) return false
  const sourceStat = fs.statSync(source)
  const destinationStat = fs.statSync(destination)
  if (sourceStat.size !== destinationStat.size) return false
  return fs.readFileSync(source).equals(fs.readFileSync(destination))
}

function syncFile(source, destination) {
  if (sameFileContent(source, destination)) return
  fs.mkdirSync(path.dirname(destination), { recursive: true })
  const temporary = `${destination}.tmp.${process.pid}`
  fs.copyFileSync(source, temporary)
  fs.renameSync(temporary, destination)
  changed = true
}

function isErrnoException(error) {
  return error instanceof Error && 'code' in error
}

function removeFile(file) {
  try {
    fs.lstatSync(file)
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') return
    throw error
  }
  fs.rmSync(file, { force: true })
  changed = true
}

function isSafeBasename(name) {
  return name !== '.' && name !== '..' && path.basename(name) === name && !name.includes('/') && !name.includes('\\')
}

function isObject(item) {
  return typeof item === 'object' && item !== null && !Array.isArray(item)
}

// The manifest names the fonts of the last build, so removed @font-face rules do
// not leave stale resources in the app bundle.
let collected
try {
  collected = await collectFontFaces({
    appRoot: appDirs.at(-1),
    moduleGraphPath: value('--module-graph') && path.resolve(value('--module-graph')),
    geaCore: value('--gea-core'),
    sharedDirs: [...appDirs.slice(0, -1), ...sharedCssDirs],
    everyFace: true,
  })
} catch (error) {
  fail(error.message)
}
const { faces, files } = collected
const desiredFonts = new Map(files.map(({ file, name }) => [name, file]))
const fontAliases = new Map(Object.entries(faces))
// Preserve licenses alongside packaged font bytes, using a font-specific name
// so independent families with OFL.txt cannot overwrite each other.
const desiredFontLicenses = new Map(files.flatMap(({ name, license }) => (license ? [[`${name}.license.txt`, license]] : [])))

let previousFonts = []
try {
  const previous = JSON.parse(fs.readFileSync(manifestPath, 'utf8'))
  if (isObject(previous) && Array.isArray(previous.fonts)) {
    previousFonts = previous.fonts.filter((item) => typeof item === 'string' && isSafeBasename(item))
  }
} catch {
  // A missing/old manifest simply means there are no previously-owned fonts.
}

const fontsDir = path.join(resourcesDir, 'Fonts')
// Fonts/ is wholly owned by this stage. Removing every undesired regular entry
// also cleans resources left by builds from before the ownership manifest was
// introduced and temporary files left by a killed copy.
if (fs.existsSync(fontsDir)) {
  for (const entry of fs.readdirSync(fontsDir, { withFileTypes: true })) {
    if ((entry.isFile() || entry.isSymbolicLink()) && !desiredFonts.has(entry.name)) {
      removeFile(path.join(fontsDir, entry.name))
    }
  }
}
for (const basename of previousFonts) {
  if (!desiredFonts.has(basename) && isSafeBasename(basename)) removeFile(path.join(fontsDir, basename))
}
for (const [basename, source] of desiredFonts) {
  syncFile(source, path.join(fontsDir, basename))
}
if (fs.existsSync(fontsDir) && fs.readdirSync(fontsDir).length === 0) {
  fs.rmdirSync(fontsDir)
}

const fontLicensesDir = path.join(resourcesDir, 'FontLicenses')
if (fs.existsSync(fontLicensesDir)) {
  for (const entry of fs.readdirSync(fontLicensesDir, {withFileTypes: true})) {
    if ((entry.isFile() || entry.isSymbolicLink()) && !desiredFontLicenses.has(entry.name))
      removeFile(path.join(fontLicensesDir, entry.name))
  }
}
for (const [name, source] of desiredFontLicenses) syncFile(source, path.join(fontLicensesDir, name))
if (fs.existsSync(fontLicensesDir) && fs.readdirSync(fontLicensesDir).length === 0) fs.rmdirSync(fontLicensesDir)

const aliasesPath = path.join(resourcesDir, 'font-aliases.json')
if (fontAliases.size) {
  // A family with one face stays a plain filename, the format older runtimes read.
  const entries = [...fontAliases].map(([alias, files]) => [alias, files.length === 1 ? (files[0] ?? '') : files])
  const contents = JSON.stringify(Object.fromEntries(entries), null, 2) + '\n'
  if (!fs.existsSync(aliasesPath) || fs.readFileSync(aliasesPath, 'utf8') !== contents) {
    const temporary = `${aliasesPath}.tmp.${process.pid}`
    fs.writeFileSync(temporary, contents)
    fs.renameSync(temporary, aliasesPath)
    changed = true
  }
} else removeFile(aliasesPath)

const windowConfig = path.join(resourcesDir, 'window.json')
for (const entry of fs.readdirSync(resourcesDir, { withFileTypes: true })) {
  if (entry.isFile() && /^window\.json\.tmp\.\d+$/.test(entry.name)) removeFile(path.join(resourcesDir, entry.name))
}
const windowText = windowConfigText(configDir)
if (windowText) {
  if (!fs.existsSync(windowConfig) || fs.readFileSync(windowConfig, 'utf8') !== windowText) {
    const temporary = `${windowConfig}.tmp.${process.pid}`
    fs.writeFileSync(temporary, windowText)
    fs.renameSync(temporary, windowConfig)
    changed = true
  }
} else removeFile(windowConfig)

const manifest = `${JSON.stringify({ fonts: [...desiredFonts.keys()].sort(), fontLicenses: [...desiredFontLicenses.keys()].sort() }, null, 2)}\n`
fs.mkdirSync(path.dirname(manifestPath), { recursive: true })
if (!fs.existsSync(manifestPath) || fs.readFileSync(manifestPath, 'utf8') !== manifest) {
  const temporary = `${manifestPath}.tmp.${process.pid}`
  fs.writeFileSync(temporary, manifest)
  fs.renameSync(temporary, manifestPath)
}

process.stdout.write(changed ? 'changed=1\n' : 'changed=0\n')
