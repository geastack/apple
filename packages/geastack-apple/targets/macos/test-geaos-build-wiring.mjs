// One build is one app. A single app never compiles, includes or links GeaOS;
// GeaOS is its own product, requested with GEA_GEAOS=1, and only that build adds
// the manifest's geaos sources and include root, -DGEA_GEAOS=1 and the
// platform's GeaOS app host. Resident apps (several apps in one binary) are gone.
import assert from 'node:assert/strict'
import { readFileSync, existsSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const read = (relative) => readFileSync(fileURLToPath(new URL(relative, import.meta.url)), 'utf8').replace(/\r\n/g, '\n')

const macos = read('./build-macos.sh')
const macosMain = read('./main/macos_main.mm')
const ios = read('../ios/build-ios.sh')
const xcode = read('../ios/generate-xcode-project.mjs')
const pkg = JSON.parse(read('../../package.json'))

// Resident apps are removed completely.
for (const file of ['./generate-resident-entry.mjs', './generate-resident-registry.mjs']) {
  assert.ok(!existsSync(fileURLToPath(new URL(file, import.meta.url))), `${file} must be gone`)
}
for (const [name, text] of [['build-macos.sh', macos], ['macos_main.mm', macosMain], ['build-ios.sh', ios], ['generate-xcode-project.mjs', xcode]]) {
  assert.doesNotMatch(text, /resident/i, `${name} must not mention resident apps`)
}
assert.doesNotMatch(macos, /apps list --target geaos/, 'a macOS build must not enumerate GeaOS apps')

// Single-app builds do not need or see GeaOS.
assert.ok(!('@geastack/geaos' in (pkg.dependencies ?? {})), '@geastack/apple must not depend on @geastack/geaos')
for (const [name, text] of [['build-macos.sh', macos], ['build-ios.sh', ios]]) {
  const gate = text.indexOf('if [[ "${GEA_GEAOS:-0}" == "1" ]]; then')
  assert.ok(gate >= 0, `${name} must gate GeaOS on GEA_GEAOS=1`)
  const before = text.slice(0, gate)
  assert.doesNotMatch(before, /GEA_GEAOS_PACKAGE_DIR/, `${name} must not resolve GeaOS before the GEA_GEAOS gate`)
  const gated = text.slice(gate, text.indexOf('\nfi\n', gate))
  assert.match(gated, /export GEA_GEAOS_PACKAGE_DIR/, `${name} exports the GeaOS package only for a GeaOS build`)
}

// macOS: geaos sources, includes, define and app host only under GEA_GEAOS=1.
const geaosBlocks = [...macos.matchAll(/if \[\[ "\$GEAOS_BUILD" == "1" \]\]; then\n([\s\S]*?)\nfi\n/g)].map((m) => m[1]).join('\n')
assert.match(geaosBlocks, /gea_geaos_include_flags/, 'GeaOS include root is added only in a GeaOS build')
assert.match(geaosBlocks, /CXX_DEFINES\+=\(-DGEA_GEAOS=1\)/, 'GEA_GEAOS=1 is defined only in a GeaOS build')
assert.match(geaosBlocks, /gea_geaos_cxx_sources/, 'GeaOS sources are added only in a GeaOS build')
assert.match(geaosBlocks, /macos_app_platform\.mm/, 'the macOS GeaOS app host is compiled only in a GeaOS build')
const outside = macos.replace(/if \[\[ "\$GEAOS_BUILD" == "1" \]\]; then\n[\s\S]*?\nfi\n/g, '')
assert.doesNotMatch(outside, /macos_app_platform\.mm"/, 'a single-app build must not compile macos_app_platform.mm')
assert.doesNotMatch(outside, /gea_geaos_(?:cxx_sources|include_flags)/, 'a single-app build must not query GeaOS sources')

// macOS main: the GeaOS host is registered only in a GeaOS build.
assert.doesNotMatch(macosMain, /resident_apps\.h|ResidentApps/, 'macos_main.mm must not use resident apps')
for (const match of macosMain.matchAll(/installAppLauncherPlatform/g)) {
  const before = macosMain.slice(0, match.index)
  assert.ok(before.lastIndexOf('#if GEA_GEAOS') > before.lastIndexOf('#endif'), 'installAppLauncherPlatform must sit under #if GEA_GEAOS')
}

// iOS/tvOS: the generator adds GeaOS only when build-ios.sh asked for it.
assert.match(ios, /GEA_GEAOS_CXX_SOURCES="\$\(gea_geaos_cxx_sources\)"/, 'build-ios.sh passes GeaOS sources only in a GeaOS build')
assert.match(xcode, /const geaosBuild = process\.env\.GEA_GEAOS === '1'/)
const sourcesList = xcode.slice(xcode.indexOf('const sources = ['), xcode.indexOf('].filter(existing)'))
assert.doesNotMatch(sourcesList, /ios_app_platform\.mm/, 'a single-app iOS build must not compile ios_app_platform.mm')
const geaosSection = xcode.slice(xcode.indexOf('if (geaosBuild) {'), xcode.indexOf('\n}\n', xcode.indexOf('if (geaosBuild) {')))
assert.match(geaosSection, /ios_app_platform\.mm/, 'the iOS GeaOS app host is added in a GeaOS build')
assert.match(geaosSection, /GEA_GEAOS_CXX_SOURCES/, 'GeaOS sources are added in a GeaOS build')
assert.match(xcode, /\.\.\.\(geaosBuild \? \['GEA_GEAOS=1'\] : \[\]\)/, 'GEA_GEAOS=1 is defined only in a GeaOS build')
assert.match(xcode, /\.\.\.\(geaosBuild \? \(process\.env\.GEA_GEAOS_INCLUDE_DIRS/, 'GeaOS include root is added only in a GeaOS build')

console.log('geaos build wiring: ok')
