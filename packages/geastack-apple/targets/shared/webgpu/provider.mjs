import { existsSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export function webGPUProvider(core, generatedDir, sdk = 'wgpu-native') {
  if (!existsSync(join(generatedDir, 'gea/webgpu/enabled'))) {
    return { sources: [], includeDirs: [], libraries: [], frameworks: [] }
  }
  const directory = fileURLToPath(new URL('.', import.meta.url))
  const vendor = resolve(process.env.GEA_WEBGPU_DIR || join(directory, 'vendor', sdk))
  const library = join(vendor, 'lib/libwgpu_native.a')
  if (!existsSync(library)) throw Error('Set GEA_WEBGPU_DIR to a WebGPU distribution built for this SDK. Missing ' + library)
  return {
    sources: [join(core, 'runtime/webgpu/webgpu_host.cpp')],
    includeDirs: [directory, join(vendor, 'include')],
    libraries: [library],
    frameworks: ['Metal', 'QuartzCore', 'CoreGraphics', 'Foundation'],
  }
}
