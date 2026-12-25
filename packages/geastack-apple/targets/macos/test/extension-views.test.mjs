import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { geaWindowsStub, runNativeTest } from './native-harness.mjs'

if (process.platform !== 'darwin') {
  console.log('SKIP: extension views require AppKit')
  process.exit(0)
}

// The real content view and window class of the app, with the real renderer:
// which view of a host extension is where, and who gets a press.
const app = readFileSync(new URL('../main/macos_main.mm', import.meta.url), 'utf8')
const first = app.indexOf('// App-owned controls consume ordinary Gea events.')
const last = app.indexOf('\n@end\n', app.indexOf('@implementation GeaContentView'))
assert.ok(first >= 0 && last > first)
const source = `
#import <AppKit/AppKit.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include "macos_background_test.h"
#include "macos_renderer.h"
#include "gea_appkit_host.h"
#include "press_bridge.h"
#include "pixel.h"
#include "ui/document.h"
#include "ui/node.h"
#include "ui/tree_internal.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
namespace gea::macos::thermalright { bool enabled() { return false; } }
${app.slice(first, last + 5)}${geaWindowsStub}
${readFileSync(new URL('./extension-views.mm', import.meta.url), 'utf8')}
`
await runNativeTest('extension-views-test', {
  sources: ['macos_renderer.mm', 'canvas_view.mm', 'press_bridge.mm', 'image_bridge.mm', 'color_convert.mm', 'font_registry.mm', 'macos_timers.mm', 'macos_display.mm', 'macos_sensors.cpp', 'macos_memory.cpp'],
  frameworks: ['GameController', 'QuartzCore', 'CoreImage'],
  source,
  args: ['none', 'map', 'surface'].map((test) => [test]),
})
