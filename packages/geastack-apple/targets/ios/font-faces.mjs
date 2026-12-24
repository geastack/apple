// The @font-face rules of an app's stylesheets, for an iOS or tvOS build: which
// font file each family names, so the build can put the files in the bundle
// and the host (main/font_registry.mm) can draw a family with its rule's file.
//
// A rule is looked for in the stylesheets under the app's folder and in those
// the module graph says the program imports, a package's for one: those are
// outside the app's folder, and the graph gives their real paths, so a
// relative url() still resolves beside the stylesheet. The first rule for a
// family wins, the app's own before a package's, as in the font generator of
// @geastack/core (generate-gea-embedded-fonts.mjs).

import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'

const SKIPPED_DIRECTORIES = new Set(['node_modules', 'dist', 'build', '.vite', '.git'])

function cssFilesUnder(dir) {
  const files = []
  const stack = [dir]
  while (stack.length > 0) {
    const current = stack.pop()
    if (!current || !fs.existsSync(current)) continue
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name)
      if (entry.isDirectory()) {
        if (!SKIPPED_DIRECTORIES.has(entry.name)) stack.push(full)
      } else if (entry.isFile() && entry.name.endsWith('.css')) {
        files.push(full)
      }
    }
  }
  return files.sort()
}

function moduleGraphCssFiles(moduleGraphPath) {
  if (!moduleGraphPath || !fs.existsSync(moduleGraphPath)) return []
  const modules = JSON.parse(fs.readFileSync(moduleGraphPath, 'utf8')).modules || []
  const files = new Set()
  for (const module of Array.isArray(modules) ? modules : Object.values(modules)) {
    const named = [module.file, module.id, ...(module.imports || []).map((imported) => imported?.resolvedId)]
    for (const name of named) {
      if (typeof name !== 'string') continue
      const file = name.split(/[?#]/, 1)[0]
      if (file.endsWith('.css') && path.isAbsolute(file) && fs.existsSync(file)) files.add(file)
    }
  }
  return [...files].sort()
}

// A rule's declarations, in order. A `;` in quotes or in url(...) ends none: a
// data: url has them.
function declarationsOf(block) {
  const parts = block.match(/(?:"[^"]*"|'[^']*'|\([^)]*\)|[^;"'(]|["'(])+/g) || []
  return parts.map((part) => {
    const colon = part.indexOf(':')
    return colon < 0 ? null : { name: part.slice(0, colon).trim().toLowerCase(), value: part.slice(colon + 1).trim() }
  }).filter(Boolean)
}

function isFile(file) {
  try {
    return fs.statSync(file).isFile()
  } catch {
    return false
  }
}

// The .ttf or .otf file a url() names, or null: a font on the web, in another
// format, or missing.
function localFontFile(url, cssFile) {
  if (!url || /^https?:\/\//i.test(url) || /^data:/i.test(url)) return null
  const written = url.split(/[?#]/, 1)[0]
  const names = [written]
  try {
    names.unshift(decodeURIComponent(written))
  } catch {
    // Not percent-encoded: a file name with a plain % in it.
  }
  for (const name of names) {
    const file = path.resolve(path.dirname(cssFile), name)
    if (/\.(ttf|otf)$/i.test(file) && isFile(file)) return file
  }
  return null
}

function fontFacesOf(cssFile) {
  const css = fs.readFileSync(cssFile, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '')
  const faces = []
  for (const [, block] of css.matchAll(/@font-face\s*\{([^}]+)\}/gi)) {
    const declarations = declarationsOf(block)
    const family = declarations.find(({ name }) => name === 'font-family')?.value.replace(/^(["'])(.*)\1$/, '$2').trim()
    if (!family) continue
    // As in CSS the last src counts, and in it the first file that is of use
    // here: a list often has a .woff2 before the .ttf. An older src is a
    // fallback, so a rule with a usable file anywhere is not lost.
    const sources = declarations.filter(({ name }) => name === 'src').reverse()
    const file = sources
      .flatMap(({ value }) => [...value.matchAll(/url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"']*))\s*\)/gi)])
      .map((url) => localFontFile((url[1] ?? url[2] ?? url[3]).trim(), cssFile))
      .find(Boolean)
    if (file) faces.push({ family, file })
  }
  return faces
}

function hashOf(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex')
}

// {
//   faces: { <family, lower case>: <its font file's name in the bundle> },
//   files: [{ file: <font file>, name: <its name in the bundle> }],
// }
// `staged` lists the files that are already going into the bundle (the app's
// assets/fonts, the packages' resources): a rule naming one of them adds no
// second copy, and no other font takes its name.
export function collectFontFaces({ appRoot, moduleGraphPath, staged = [] }) {
  const cssFiles = cssFilesUnder(appRoot)
  const seen = new Set(cssFiles)
  for (const file of moduleGraphCssFiles(moduleGraphPath)) {
    if (!seen.has(file)) cssFiles.push(file)
  }
  const faces = {}
  const files = []
  // The bundle is flat, and usually on a disk that ignores case: one file per
  // lower-case name.
  const bundled = new Map()
  for (const file of staged) bundled.set(path.basename(file).toLowerCase(), { name: path.basename(file), real: fs.realpathSync(file) })
  const bundledNameOf = (file) => {
    const real = fs.realpathSync(file)
    for (const entry of bundled.values()) if (entry.real === real) return entry.name
    let name = path.basename(file)
    const taken = bundled.get(name.toLowerCase())
    if (taken) {
      // Two packages can bring the same font, or two fonts of one file name.
      const hash = hashOf(real)
      if (isFile(taken.real) && hashOf(taken.real) === hash) return taken.name
      const extension = path.extname(name)
      name = `${path.basename(name, extension)}-${hash.slice(0, 12)}${extension}`
      const again = bundled.get(name.toLowerCase())
      if (again) return again.name
    }
    bundled.set(name.toLowerCase(), { name, real })
    files.push({ file, name })
    return name
  }
  for (const cssFile of cssFiles) {
    for (const { family, file } of fontFacesOf(cssFile)) {
      const key = family.toLowerCase()
      if (!(key in faces)) faces[key] = bundledNameOf(file)
    }
  }
  return { faces, files }
}
