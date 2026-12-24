// The window settings the macOS main reads from Resources/window.json: an app's
// macos.json, overlaid with `gea.targets.macos.window` from its package.json
// (size, title bar, appearance, `vsync`, `fullscreen`), plus the app's
// `cssDevicePixelRatio` for the macOS target. Returns the JSON text,
// or '' when the app configures nothing.
//
// Run directly, it writes that file: node window-config.mjs <appDir> <out>
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

function isObject(value) {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch {
    return null
  }
}

function field(value, key) {
  return isObject(value) ? value[key] : undefined
}

export function windowConfigText(appDir) {
  if (!appDir) return ''
  const file = readJson(path.join(appDir, 'macos.json'))
  const gea = field(readJson(path.join(appDir, 'package.json')), 'gea')
  const macos = field(field(gea, 'targets'), 'macos')
  const fromPackage = field(macos, 'window')
  // The app's CSS device pixel ratio for this target: points per CSS px.
  const ratio = Number(field(macos, 'cssDevicePixelRatio') ?? field(gea, 'cssDevicePixelRatio'))
  const cssDevicePixelRatio = ratio > 0 ? { cssDevicePixelRatio: ratio } : {}
  if (!file && !fromPackage && !cssDevicePixelRatio.cssDevicePixelRatio) return ''
  const base = isObject(file) ? file : {}
  // The main reads `window` when present, else the whole file (flat macos.json).
  const baseWindow = base.window ?? base
  const window = {
    ...(isObject(baseWindow) ? baseWindow : {}),
    ...(isObject(fromPackage) ? fromPackage : {}),
  }
  return `${JSON.stringify({ ...base, ...cssDevicePixelRatio, window }, null, 2)}\n`
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [appDir = '', out = ''] = process.argv.slice(2)
  const text = windowConfigText(appDir)
  if (text) fs.writeFileSync(out, text)
  else fs.rmSync(out, { force: true })
}
