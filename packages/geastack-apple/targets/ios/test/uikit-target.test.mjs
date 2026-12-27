import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { appleSdkFixture, generateAppleBridgeMetadata } from '../../../dist/index.js'

const driver = readFileSync(new URL('../build-ios.sh', import.meta.url), 'utf8')
const generate = driver.match(/^generate_app\(\) \{[\s\S]*?^\}/m)?.[0]
assert.ok(generate)

// Run the actual argument builder. Replace CLI discovery and capture the
// invocation at the Core boundary without starting Xcode or a simulator.
for (const target of ['ios', 'tvos']) {
  test(`UIKit driver reports ${target} to Core`, () => {
    const script = `
      set -e
      GEA_APPLE_UIKIT_PLATFORM="$1"
      export GEA_APPLE_UIKIT_PLATFORM
      GEA_CLI=cli
      ROOT_DIR=.
      GEA_CORE=core
      build_font_args=()
      node() {
        case "$1" in
          cli) if [[ "$5" == --json ]]; then echo '{}'; else printf '/app\\tindex.tsx\\tgea\\tApp\\n'; fi ;;
          */app-compiler-plugins.mjs) return 0 ;;
          -e) command node "$@" ;;
          core/scripts/build-gea-vite-geatsc.mjs) printf '%s\\n' "$@" ;;
          *) return 1 ;;
        esac
      }
      ${generate}
      generate_app sample out
    `
    const args = execFileSync('bash', ['-c', script, 'test', target], { encoding: 'utf8' }).trim().split('\n')
    assert.ok(args.includes('--apple-platform'))
    assert.equal(args[args.indexOf('--apple-platform') + 1], target)
  })
}

test('tvOS retains AppKit class shells and exposes only UIKit bridge members', () => {
  const prior = process.env.GEA_APPLE_UIKIT_PLATFORM
  try {
    delete process.env.GEA_APPLE_UIKIT_PLATFORM
    const full = generateAppleBridgeMetadata(appleSdkFixture)
    assert.ok(full.functions['AppKit.installRootView'])
    process.env.GEA_APPLE_UIKIT_PLATFORM = 'tvos'
    const tv = generateAppleBridgeMetadata(appleSdkFixture)
    assert.ok(tv.functions['UIKit.installRootView'])
    assert.ok(tv.classes['UIKit.UILabel']?.properties.text)
    assert.deepEqual(tv.classes['AppKit.NSTextField']?.properties, {})
    assert.deepEqual(tv.classes['AppKit.NSTextField']?.methods, {})
    assert.ok(!Object.keys(tv.functions).some((key) => key.startsWith('AppKit.')))
    assert.ok(!Object.keys(tv.constants).some((key) => key.startsWith('AppKit.')))
    assert.deepEqual(generateAppleBridgeMetadata({ frameworks: appleSdkFixture.frameworks }), full)
    delete process.env.GEA_APPLE_UIKIT_PLATFORM
    assert.deepEqual(generateAppleBridgeMetadata(appleSdkFixture), full)
  } finally {
    if (prior === undefined) delete process.env.GEA_APPLE_UIKIT_PLATFORM
    else process.env.GEA_APPLE_UIKIT_PLATFORM = prior
  }
})
