#!/usr/bin/env node

import fs from 'node:fs'
import path from 'node:path'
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
const appDirs = values('--app-dir').map((item) => path.resolve(item))
const sharedCssDirs = values('--shared-css-dir').map((item) => path.resolve(item))
const moduleGraphs = values('--module-graph').map((item) => path.resolve(item))

if (!value('--resources-dir') || !value('--manifest')) {
  fail('usage: sync-resources.mjs --resources-dir <dir> --manifest <file> [--config-dir <dir>] [--app-dir <dir> ...] [--shared-css-dir <dir> ...] [--module-graph <gea-module-graph.json> ...]')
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

// Every stylesheet the compiled app imports, from the module graph its build
// wrote. This is the authority on which @font-face rules the app uses:
// walking the app's own folder misses CSS reached through imports, such as a
// workspace package of shared styles (import "../../shared").
function moduleGraphCss(graphPath) {
  let graph
  try {
    graph = JSON.parse(fs.readFileSync(graphPath, 'utf8'))
  } catch {
    return []
  }
  const files = new Set()
  const modules = isObject(graph) && Array.isArray(graph.modules) ? graph.modules : []
  for (const module of modules) {
    if (!isObject(module)) continue
    const imports = Array.isArray(module.imports) ? module.imports.map((item) => (isObject(item) ? item.resolvedId : undefined)) : []
    for (const id of [module.file, module.id, ...imports]) {
      if (typeof id !== 'string') continue
      const file = id.split(/[?#]/, 1)[0] ?? ''
      if (file.endsWith('.css') && fs.existsSync(file) && fs.statSync(file).isFile()) files.add(file)
    }
  }
  return [...files]
}

function walkCss(root, visit) {
  if (!root || !fs.existsSync(root)) return
  for (const entry of fs.readdirSync(root, { withFileTypes: true })) {
    if (entry.name === 'node_modules' || entry.name === 'dist') continue
    const full = path.join(root, entry.name)
    if (entry.isDirectory()) walkCss(full, visit)
    else if (entry.isFile() && entry.name.endsWith('.css')) visit(full)
  }
}

// Match the build's historical first-source-wins behavior for basename
// collisions, but keep an owned manifest so removed @font-face declarations do
// not leave stale resources in the app bundle.
const desiredFonts = new Map()
const desiredFontLicenses = new Map()
// font-family (lowercased) -> every file its @font-face rules name, in order.
// A family declared once per weight (Inter 400/500/600) keeps all of its
// faces; the macOS font registry picks the face closest to the requested
// weight. Before this only the first rule's file was kept, so every weight of
// such a family rendered as the first one.
const fontAliases = new Map()
function visitCss(cssPath) {
  const css = fs.readFileSync(cssPath, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '')
  const facePattern = /@font-face\s*\{([^}]+)\}/gi
  let face
  while ((face = facePattern.exec(css)) !== null) {
    const body = face[1] ?? ''
    const source = body.match(/src\s*:\s*url\(\s*(?:"([^"]+)"|'([^']+)'|([^)"']+))\s*\)/i)
    if (!source) continue
    const raw = (source[1] || source[2] || source[3] || '').trim()
    if (!raw || /^https?:\/\//i.test(raw) || raw.startsWith('data:')) continue
    const clean = raw.split(/[?#]/, 1)[0] ?? ''
    const resolved = path.resolve(path.dirname(cssPath), clean)
    if (!fs.existsSync(resolved) || !fs.statSync(resolved).isFile()) continue
    const basename = path.basename(resolved)
    const family = body.match(/(?:^|;)\s*font-family\s*:\s*(?:"([^"]+)"|'([^']+)'|([^;]+))/i)
    const alias = (family?.[1] || family?.[2] || family?.[3] || '').trim().toLowerCase()
    if (alias && (!desiredFonts.has(basename) || desiredFonts.get(basename) === resolved)) {
      const files = fontAliases.get(alias) ?? []
      if (!files.includes(basename)) files.push(basename)
      fontAliases.set(alias, files)
    }
    if (!desiredFonts.has(basename)) desiredFonts.set(basename, resolved)
    // The module graph may point to a staged font without its license.
    // Accept a license from the original directory only for identical bytes.
    const selected = desiredFonts.get(basename)
    if (!desiredFontLicenses.has(`${basename}.license.txt`) &&
        (selected === resolved || fs.readFileSync(selected).equals(fs.readFileSync(resolved)))) {
      // Preserve licenses alongside packaged font bytes, using a font-specific
      // name so independent families with OFL.txt cannot overwrite each other.
      const familyName = path.parse(basename).name.split('-')[0]
      for (const name of [`${familyName}-OFL.txt`, 'OFL.txt', 'LICENSE.txt', 'LICENSE']) {
        const license = path.join(path.dirname(resolved), name)
        if (fs.existsSync(license) && fs.statSync(license).isFile()) {
          desiredFontLicenses.set(`${basename}.license.txt`, license)
          break
        }
      }
    }
  }
}

for (const graph of moduleGraphs) for (const cssPath of moduleGraphCss(graph)) visitCss(cssPath)
for (const root of [...appDirs, ...sharedCssDirs]) walkCss(root, visitCss)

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
