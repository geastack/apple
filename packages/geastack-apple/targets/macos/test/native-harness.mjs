// Builds a native AppKit test against the real engine and the macOS sources it
// names, then runs it. The engine is linked whole and dead-stripped: its parts
// reach each other through the tree, so a hand-picked subset never links.
import { execFile, execFileSync } from 'node:child_process'
import { mkdirSync, readdirSync, writeFileSync } from 'node:fs'
import { availableParallelism } from 'node:os'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'

const run = promisify(execFile)
const root = resolve(fileURLToPath(new URL('../../../../../', import.meta.url)))
const pkg = resolve(process.env.GEA_NATIVE_TEST_PACKAGES_ROOT || `${root}/node_modules/@geastack`)
const main = fileURLToPath(new URL('../main/', import.meta.url))
const dist = `${root}/packages/geastack-apple/dist`

const flags = [
  '-std=c++20', '-O0', '-g0', '-ffunction-sections', '-fdata-sections',
  // The capacities and pixel format build-macos.sh gives every framework TU.
  '-DGEA_EMBEDDED_PIXEL_FORMAT=1', '-DGEA_EMBEDDED_MAX_NODES=8192', '-DGEA_EMBEDDED_MAX_IMAGES=8192',
  '-DGEA_EMBEDDED_ENABLE_VIRTUAL_KEYBOARD=0', '-DGEA_EMBEDDED_GIF_C_API',
  ...['core/include', 'core', 'host/include', 'host', 'engine', 'engine/ui', 'elements', 'elements/ui',
    'engine/vendor/stb', 'engine/vendor/AnimatedGIF'].map((dir) => `-I${pkg}/${dir}`),
  `-I${main}`, `-I${main}/../include`,
]

// The engine reaches the host's asset loader and audio player only through
// attributes these tests never set; the real ones would pull in the whole host.
const hostStubs = `#include <string>
#include "audio.h"
extern "C" double gea_host_image_acquire_asset_path(const char *, bool *owned) {
  if (owned) *owned = false;
  return -1;
}
bool gea::platform::audio::AudioSystem::playFile(const std::string &) { return false; }
// The engine's <lottie> element (engine 0.1.52+) reads its file through this.
namespace gea::host {
bool programAssetLookup(const char *, const unsigned char **, unsigned long *) { return false; }
}
`

// For a test that embeds GeaContentView from macos_main.mm. The window registry
// (macos_windows.mm) is not built there; the view only asks it to drag.
export const geaWindowsStub = `
@implementation GeaWindows
+ (BOOL)dragMainWindow:(NSWindow *)window withEvent:(NSEvent *)event root:(int)root { return NO; }
@end
`

// Asserts that a mounted button's title is readable, in light and in dark mode.
// The bezel is translucent, so its pixels are measured over the window's
// background, as WCAG relative luminance.
export const buttonTitleContrast = `
static double relativeLuminance(CGFloat r, CGFloat g, CGFloat b) {
  auto linear = [](double c) { return c <= .04045 ? c / 12.92 : std::pow((c + .055) / 1.055, 2.4); };
  return .2126 * linear(r) + .7152 * linear(g) + .0722 * linear(b);
}
static double titleContrast(NSButton *button) {
  NSBitmapImageRep *rep = [button bitmapImageRepForCachingDisplayInRect:button.bounds];
  assert(rep);
  [button cacheDisplayInRect:button.bounds toBitmapImageRep:rep];
  __block NSColor *behind = nil;
  [button.window.effectiveAppearance performAsCurrentDrawingAppearance:^{
    behind = [NSColor.windowBackgroundColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  }];
  assert(behind);
  double low = 1, high = 0;
  for (NSInteger y = rep.pixelsHigh / 4; y < 3 * rep.pixelsHigh / 4; ++y)
    for (NSInteger x = rep.pixelsWide / 5; x < 4 * rep.pixelsWide / 5; ++x) {
      NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
      const CGFloat a = c.alphaComponent;
      const double l = relativeLuminance(c.redComponent * a + behind.redComponent * (1 - a),
        c.greenComponent * a + behind.greenComponent * (1 - a), c.blueComponent * a + behind.blueComponent * (1 - a));
      low = std::min(low, l);
      high = std::max(high, l);
    }
  return (high + .05) / (low + .05);
}
static void assertTitleReadable(NSButton *button) {
  NSWindow *window = button.window;
  NSAppearance *before = window.appearance;
  for (NSAppearanceName name in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
    window.appearance = [NSAppearance appearanceNamed:name];
    const double contrast = titleContrast(button);
    std::fprintf(stderr, "button title contrast: %s %.2f\\n", name.UTF8String, contrast);
    assert(contrast >= 4.5);
  }
  window.appearance = before;
}
`

// What the renderer and the content view ask about a host extension's views.
const hostViews = ['macos_extension_views.mm', 'appkit_host.mm']

const cpp = (dir) => readdirSync(`${pkg}/${dir}`).filter((file) => file.endsWith('.cpp')).map((file) => `${pkg}/${dir}/${file}`)

// `test` is the test's source file, or `source` its text. `env` adds variables
// to the executable's environment.
export async function runNativeTest(name, { sources = [], test, source, frameworks = [], args = [[]], env: extraEnv = {} }) {
  const objects = `${dist}/${name}-objects`
  mkdirSync(objects, { recursive: true })
  // program.cpp holds the loaded program the engine's font lookup asks for.
  const units = [...cpp('engine'), ...cpp('engine/ui'), ...cpp('elements/ui'), `${pkg}/core/events.cpp`, `${pkg}/core/program.cpp`,
    `${main}/../../shared/pointer_claim.cpp`]
  const jobs = units.map((file, index) => [file, `${objects}/${index}.o`, flags])
  jobs.push([`${pkg}/engine/vendor/AnimatedGIF/AnimatedGIF.c`, `${objects}/gif.o`, ['-O0', '-DGEA_EMBEDDED_GIF_C_API']])
  writeFileSync(`${objects}/host-stubs.cpp`, hostStubs)
  jobs.push([`${objects}/host-stubs.cpp`, `${objects}/host-stubs.o`, flags])
  const requestedJobs = Number(process.env.GEA_NATIVE_TEST_JOBS || Math.min(4, availableParallelism()))
  if (!Number.isSafeInteger(requestedJobs) || requestedJobs < 1 || requestedJobs > availableParallelism())
    throw new Error('GEA_NATIVE_TEST_JOBS must be a positive integer within available parallelism')
  const width = requestedJobs
  for (let at = 0; at < jobs.length; at += width)
    await Promise.all(jobs.slice(at, at + width).map(([file, object, options]) =>
      run(file.endsWith('.c') ? 'clang' : 'clang++', [...options, '-c', file, '-o', object])))
  // canvas_view.mm presents through an IOSurface.
  const linked = ['AppKit', ...(sources.includes('canvas_view.mm') ? ['IOSurface'] : []), ...frameworks]
  const executable = `${dist}/${name}`
  execFileSync('clang++', [
    // -no_deduplicate keeps identical functions at distinct addresses, as the
    // runtime's address-keyed callables need (see build-macos.sh).
    ...flags, '-fobjc-arc', '-Wl,-dead_strip', '-Wl,-no_deduplicate',
    ...jobs.map(([, object]) => object),
    ...[...new Set([...hostViews, ...sources])].map((file) => `${main}/${file}`),
    '-x', 'objective-c++', test ?? '-', ...linked.flatMap((framework) => ['-framework', framework]), '-o', executable,
  ], { input: source, stdio: [source === undefined ? 'ignore' : 'pipe', 'inherit', 'inherit'] })
  // Tests that write snapshots may only write inside the package dist directory.
  const env = { ...process.env, ...extraEnv, GEA_NATIVE_SNAPSHOT_DIR: dist }
  for (const argv of args) execFileSync(executable, argv, { stdio: 'inherit', env })
}
