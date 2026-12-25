// The @font-face rules of an app's stylesheets, for an iOS, tvOS or macOS build:
// which font file each family names, so the build can put the files in the
// bundle and the host (its main/font_registry.mm) can draw a family with its
// rule's file.
//
// A rule is looked for in the stylesheets under the app's folder, in those the
// module graph says the program imports, a package's for one, and in those all
// of these @import. The ones outside the app's folder keep their real paths, so
// a relative url() still resolves beside the stylesheet. A family has one file
// here: the app's own rules come before a package's, and among them the regular
// weight and style, with Latin letters, wins. That is the choice of the font
// generator of @geastack/core (generate-gea-embedded-fonts.mjs), which measures
// and bakes the same families: keep the two alike.

import crypto from 'node:crypto'
import fs from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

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

// The file a url() names beside its stylesheet, or null: on the web, inline or
// missing.
function localUrlFile(url, cssFile) {
  if (!url || /^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(url)) return null
  const written = url.split(/[?#]/, 1)[0]
  const names = [written]
  try {
    names.unshift(decodeURIComponent(written))
  } catch {
    // Not percent-encoded: a file name with a plain % in it.
  }
  for (const name of names) {
    const file = path.resolve(path.dirname(cssFile), name)
    if (isFile(file)) return file
  }
  return null
}

// Resolves a package's stylesheet as Vite does for an @import, so that its
// `style` field and `style` export condition count. Vite is @geastack/core's.
// Without it, a path in an installed package is still found by its folder.
function packageCssResolver(appRoot, geaCore) {
  let resolver = null
  const load = async () => {
    try {
      const vite = createRequire(path.join(fs.realpathSync(geaCore), 'package.json')).resolve('vite')
      const { resolveConfig } = await import(pathToFileURL(vite).href)
      const config = await resolveConfig(
        { root: appRoot, configFile: false, envFile: false, logLevel: 'silent' }, 'build', 'production', 'production')
      return config.createResolver({
        extensions: ['.css'],
        mainFields: ['style'],
        conditions: ['style', 'development|production'],
        tryIndex: false,
        preferRelative: true,
      })
    } catch {
      return async () => undefined
    }
  }
  return async (id, cssFile) => {
    resolver ??= load()
    // A subpath the package does not export throws.
    const found = await (await resolver)(id, cssFile).catch(() => undefined)
    if (found) return found
    for (let dir = path.dirname(cssFile); ; dir = path.dirname(dir)) {
      const file = path.join(dir, 'node_modules', id)
      if (isFile(file)) return fs.realpathSync(file)
      if (dir === path.dirname(dir)) return undefined
    }
  }
}

// The local stylesheets a stylesheet's @import rules name.
async function cssImportFiles(css, cssFile, resolvePackageCss) {
  const files = []
  // A minifier leaves no space before a quote.
  const rules = /@import(?:\s+|(?=["']))(?:url\(\s*)?(?:"([^"]*)"|'([^']*)'|([^"'()\s;]+))/gi
  for (const match of css.matchAll(rules)) {
    const url = (match[1] ?? match[2] ?? match[3]).trim()
    if (!url || /^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(url)) continue
    let file = localUrlFile(url, cssFile)
    if (!file && !/^[./]/.test(url)) file = await resolvePackageCss(url.split(/[?#]/, 1)[0], cssFile)
    if (file?.endsWith('.css') && isFile(file)) files.push(path.normalize(file))
  }
  return files
}

// How far a rule is from regular text, 0 being it. Among weights it is CSS's
// order for a wanted 400: up to 500, then the lighter ones, then the bolder.
function distanceFromRegular(valueOf) {
  const weights = (valueOf('font-weight') ?? 'normal').toLowerCase().split(/\s+/)
    .map((weight) => ({ normal: 400, bold: 700 })[weight] ?? Number(weight))
    .filter(Number.isFinite)
  const low = weights.length > 0 ? Math.min(...weights) : 400
  const high = weights.length > 0 ? Math.max(...weights) : 400
  let distance = 0
  if (low > 500) distance = low
  else if (low > 400) distance = low - 400
  else if (high < 400) distance = 500 - high
  return distance + ((valueOf('font-style') ?? 'normal').toLowerCase() === 'normal' ? 0 : 10000)
}

// Whether a unicode-range has the letter A. One that cannot be read limits
// nothing.
function hasLatin(range) {
  if (!range) return true
  for (const part of range.split(',')) {
    const match = part.trim().match(/^u\+([0-9a-f?]{1,6})(?:-([0-9a-f]{1,6}))?$/i)
    if (!match) return true
    const first = parseInt(match[1].replaceAll('?', '0'), 16)
    const last = parseInt(match[2] ?? match[1].replaceAll('?', 'f'), 16)
    if (first <= 0x41 && last >= 0x41) return true
  }
  return false
}

// The most regular of a family's rules, the first of equals. A family can be
// split into files by unicode-range, with Latin seldom the first: a file
// without it would leave most text to another font.
function chooseFace(faces) {
  const nearest = Math.min(...faces.map(({ distance }) => distance))
  const equals = faces.filter(({ distance }) => distance === nearest)
  return equals.find(({ latin }) => latin) ?? equals[0]
}

// The rules of a family for a host that picks a file by weight: the chosen one
// first, then those of other weights. Not those of another style or without
// Latin: the host knows a file by its weight alone.
function facesOfEveryWeight(faces) {
  const chosen = chooseFace(faces)
  const upright = (face) => face.distance < 10000
  return [chosen, ...faces.filter((face) => face !== chosen && face.latin === chosen.latin && upright(face) === upright(chosen))]
}

function fontFacesOf(css, cssFile) {
  const faces = []
  for (const [, block] of css.matchAll(/@font-face\s*\{([^}]+)\}/gi)) {
    const declarations = declarationsOf(block)
    // The last declaration of a name counts.
    const valueOf = (wanted) => declarations.findLast(({ name }) => name === wanted)?.value
    const family = valueOf('font-family')?.replace(/^(["'])(.*)\1$/, '$2').trim()
    if (!family) continue
    // As in CSS the last src counts, and in it the first file that is of use
    // here: a list often has a .woff2 before the .ttf. An older src is a
    // fallback, so a rule with a usable file anywhere is not lost.
    const sources = declarations.filter(({ name }) => name === 'src').reverse()
    const file = sources
      .flatMap(({ value }) => [...value.matchAll(/url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"']*))\s*\)/gi)])
      .map((url) => localUrlFile((url[1] ?? url[2] ?? url[3]).trim(), cssFile))
      .find((named) => named && /\.(ttf|otf)$/i.test(named))
    if (file) faces.push({ family, file, distance: distanceFromRegular(valueOf), latin: hasLatin(valueOf('unicode-range')) })
  }
  return faces
}

function hashOf(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex')
}

// The license beside a font file, or null: the family's own (`Inter-OFL.txt` for
// `Inter-Bold.ttf`) before one for the whole folder. The bundle names it after
// the font (`<font>.license.txt`), so that two families' OFL.txt do not collide.
export function fontLicenseOf(file) {
  const family = path.parse(file).name.split('-')[0]
  return [`${family}-OFL.txt`, 'OFL.txt', 'LICENSE.txt', 'LICENSE'].map((name) => path.join(path.dirname(file), name)).find(isFile) ?? null
}

// {
//   faces: { <family, lower case>: <its font file's name in the bundle> },
//   files: [{ file: <font file>, name: <its name in the bundle>, license: <its license file, if it has one> }],
// }
// `staged` lists the files that are already going into the bundle (the app's
// assets/fonts, the packages' resources): a rule naming one of them adds no
// second copy, and no other font takes its name. `geaCore` is the folder of
// @geastack/core, whose Vite resolves an @import of a package. `sharedDirs` are
// folders of stylesheets that count as imported ones. `everyFace` is for macOS,
// which draws a family with the file nearest to the wanted weight: a family with
// several files then has a list of names in `faces`, the regular one first. And
// `files` has the file of every rule, since an app can also name a font file's
// own family.
export async function collectFontFaces({ appRoot, moduleGraphPath, staged = [], geaCore = '', sharedDirs = [], everyFace = false }) {
  const own = appRoot ? cssFilesUnder(appRoot) : []
  const imported = []
  const seen = new Set(own)
  const add = (file) => {
    if (seen.has(file)) return
    seen.add(file)
    imported.push(file)
  }
  moduleGraphCssFiles(moduleGraphPath).forEach(add)
  for (const dir of sharedDirs) cssFilesUnder(dir).forEach(add)
  const resolvePackageCss = packageCssResolver(appRoot || process.cwd(), geaCore)
  // Family, lower case -> its rules, the app's own and the imported ones.
  const families = new Map()
  for (const [place, cssFiles] of [own, imported].entries()) {
    // `imported` grows while it is read, by what each stylesheet imports.
    for (const cssFile of cssFiles) {
      const css = fs.readFileSync(cssFile, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '')
      ;(await cssImportFiles(css, cssFile, resolvePackageCss)).forEach(add)
      for (const face of fontFacesOf(css, cssFile)) {
        const key = face.family.toLowerCase()
        if (!families.has(key)) families.set(key, [[], []])
        families.get(key)[place].push(face)
      }
    }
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
  for (const [key, [ownFaces, importedFaces]] of families) {
    const rules = ownFaces.length > 0 ? ownFaces : importedFaces
    const names = (everyFace ? facesOfEveryWeight(rules) : [chooseFace(rules)]).map(({ file }) => bundledNameOf(file))
    const unique = [...new Set(names)]
    faces[key] = unique.length > 1 ? unique : unique[0]
  }
  if (everyFace) for (const [ownFaces, importedFaces] of families.values()) for (const { file } of [...ownFaces, ...importedFaces]) bundledNameOf(file)
  // A stylesheet can name a staged copy of a font, without its license: then
  // the license beside another rule's file counts, if that is the same font.
  const named = [...families.values()].flat(2).map(({ file }) => file)
  for (const entry of files) {
    const isCopy = (file) => file && path.basename(file) === path.basename(entry.file) && hashOf(file) === hashOf(entry.file)
    const license = fontLicenseOf(entry.file) ?? named.filter(isCopy).map(fontLicenseOf).find(Boolean)
    if (license) entry.license = license
  }
  return { faces, files }
}
