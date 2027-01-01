// The pinned wgpu-native release has iOS archives but no tvOS build.
// Build its Metal backend with the same WebGPU headers for both tvOS SDKs.
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const sdk = process.argv[2]
if (!['appletvos', 'appletvsimulator'].includes(sdk)) throw Error('Expected appletvos or appletvsimulator')
const triple = sdk === 'appletvos' ? 'aarch64-apple-tvos' : 'aarch64-apple-tvos-sim'
const vendor = fileURLToPath(new URL('./vendor/', import.meta.url))
const output = resolve(process.env.GEA_WEBGPU_DIR || join(vendor, sdk))
const source = join(vendor, 'wgpu-native-29.0.1.1')
const sdkRoot = execFileSync('xcrun', ['--sdk', sdk, '--show-sdk-path'], { encoding: 'utf8' }).trim()

async function download(url, hash) {
  const response = await fetch(url)
  if (!response.ok) throw Error(url + ' returned ' + response.status)
  const data = Buffer.from(await response.arrayBuffer())
  if (createHash('sha256').update(data).digest('hex') !== hash) throw Error('Unexpected contents for ' + url)
  return data
}

const archive = await download(
  'https://codeload.github.com/gfx-rs/wgpu-native/tar.gz/refs/tags/v29.0.1.1',
  '6008651e1d10022d4ded15b69405b4ba88577be5d623938ba98ad241b2cbf818'
)
const header = await download(
  'https://raw.githubusercontent.com/webgpu-native/webgpu-headers/673658bc2bd70ec39fc55ebe6bb0173cf6d0a603/webgpu.h',
  'a483031c3fed05ea5dd1c74082a71676c46c5b2b820ccca10da515c033efc997'
)
mkdirSync(vendor, { recursive: true })
execFileSync('tar', ['-xzf', '-', '-C', vendor], { input: archive })
writeFileSync(join(source, 'ffi/webgpu-headers/webgpu.h'), header)

// Without these cfg arms the C wrapper aborts on a valid CAMetalLayer.
for (const name of ['conv.rs', 'lib.rs']) {
  const file = join(source, 'src', name)
  const text = readFileSync(file, 'utf8')
  const condition = 'any(target_os = "ios", target_os = "macos")'
  if (!text.includes(condition)) throw Error('Missing Metal platform condition in ' + name)
  writeFileSync(file, text.replaceAll(condition, 'any(target_os = "ios", target_os = "macos", target_os = "tvos")'))
}
execFileSync('cargo', [
  'build', '-j', '3', '-Zbuild-std=std,panic_abort', '--locked', '--target', triple,
  '--release', '--no-default-features', '--features', 'metal,wgsl'
], { cwd: source, stdio: 'inherit', env: { ...process.env, SDKROOT: sdkRoot, CARGO_TARGET_DIR: join(source, 'target') } })
mkdirSync(join(output, 'include/webgpu'), { recursive: true })
mkdirSync(join(output, 'lib'), { recursive: true })
writeFileSync(join(output, 'include/webgpu/webgpu.h'), header)
copyFileSync(join(source, 'target', triple, 'release/libwgpu_native.a'), join(output, 'lib/libwgpu_native.a'))
