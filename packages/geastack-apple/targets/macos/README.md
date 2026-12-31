# macOS target

Build a Gea app as a native Cocoa Mac app — `<Button>` becomes
`NSButton`, `<Text>` becomes `NSTextField`, `<View>` becomes `NSView`,
`<Image>` becomes `NSImageView`, `<canvas>` is a custom `NSView` backed by
CoreGraphics, `<virtual-list>` is `NSScrollView`. The flex layout engine
in `@geastack/engine`'s `ui/layout.cpp` computes frames; AppKit draws.

## Build

The app needs `@geastack/apple` and `@geastack/cli` in its dependencies and
`"macos": true` under `gea.targets` in its `package.json`. From the app folder:

    npx gea run --target macos

builds the app and opens it. `npx gea build --target macos` builds only; the
bundle is `dist/macos/<app-id>/<AppName>.app`. `gea run --target macos` needs
`@geastack/cli` 0.1.117 or later; with an older CLI, build and then
`open dist/macos/<app-id>/<AppName>.app`.

`gea build --target macos` runs this package's `build-macos.sh <app-id>` with
the app's build configuration. The script can also be run directly from the
app folder as `node_modules/@geastack/apple/targets/macos/build-macos.sh
<app-id>`.

## Where the build writes

Everything this target produces lands under the **app project** being built,
never under this package: `<app>/dist/macos/<app-id>/<AppName>.app` for the
bundle, `<app>/dist/macos/<app-id>/build/` for objects and PCHs, and
`<app>/dist/macos/.generated/<app-id>/` for the generated C++. The app is the
directory the build runs in: `gea build` runs this script in the app, and a
direct run uses the invocation directory.

Output does not go under the package because the package lives in the app's
`node_modules`, which npm replaces on reinstall. Set `GEA_MACOS_OUTPUT_DIR` to
put the whole tree elsewhere.

The build compiles the app's entry through geatsc into
`dist/macos/.generated/<app-id>/` and links the generated C++ into the bundle;
a geatsc failure for a resolved app fails the build. Only when `<app-id>`
resolves to no app with an entry file does the build fall back to the built-in
smoke app (`main/macos_smoke_app.cpp`), which exercises View / Text / Button /
event dispatch.

## Hard-muted builds

Setting `GEA_MACOS_HARD_MUTE_SOURCE` (absolute path to the committed native
audio source) and `GEA_MACOS_HARD_MUTE_GATE` (the mute literal it contains)
together makes the build record and check that the signed executable was built
from that source with the gate present. It writes
`dist/macos/<app-id>/build/hard-mute-artifact-provenance.json`;
`preflight-hard-muted-artifact.mjs verify` re-checks a binary against it
without launching it. Setting only one of the two variables is an error.

## Architecture

    JSX (or smoke C++) → Document / Tree mutations → Tree::computeLayout
      → MacosRenderer::sync (walks the laid-out tree)
        → ensureViewForNode dispatches on NodeType
          → NSView / NSTextField / NSButton / NSImageView / GeaCanvasView
            / NSScrollView
          → applyViewStyle (frame, background, border, cornerRadius,
            opacity, rotation, masksToBounds)
          → applyTypeSpecificProps (per-type content)

The display-list pipeline (`ui/render.cpp`, `ui/dirty_regions.cpp`) is
bypassed on this target — AppKit owns its own invalidation. The
custom touch/momentum code in `ui/input.cpp` is bypassed too;
NSClickGestureRecognizer (on Views/anything with a pressId) and
NSButton target/action dispatch Click+Press events back into
`Tree::dispatchEvent`. NSScrollView gives VirtualList native momentum
and elastic boundaries.

The only intrusive change to the framework is `Tree::computeLayout`
(peer of `refresh`) — it runs just the flex pass without building a
display list, so other targets keep calling `refresh()` unchanged.

## Frame loop

`main/macos_main.mm` drives frames from the window's `CADisplayLink` on
macOS 14 and later, at the screen's maximum refresh rate (following the window
between displays). On older macOS, or when the app's window config sets
`"vsync": false`, it uses a fast `NSTimer` instead; with `vsync: false` frames
run uncapped. Both are scheduled on `NSRunLoopCommonModes` so the loop keeps
firing during live window-resize and other event-tracking modes. The window
config is `macos.json` in the app folder overlaid with
`gea.targets.macos.window` from its `package.json` (`width`, `height`,
`vsync`, `fullscreen`, ...), bundled as `Resources/window.json` together
with the app's `cssDevicePixelRatio` (`gea.targets.macos.cssDevicePixelRatio`,
else `gea.cssDevicePixelRatio`): points per CSS px, as on the boards. The
window's `width` and `height` are points; pointer `clientX`/`clientY` reach
listeners in CSS px. Each tick:

1. `Application::frame(timestampMs)` lets the app update state
2. Force `style.width/height` on the mounted root to the current window
   content size — this is the macOS convention that makes the root
   viewport track resize automatically
3. `Tree::computeLayout(root, w, h)`
4. `MacosRenderer::sync(rootView, root)`

## Windows (`<window>`)

A `<window>` element anywhere in the tree is its own titled, resizable
NSWindow in the same process, showing the element's children
(`main/macos_windows.mm`). A menu bar app (`MenuBar.install`) uses it for a
full window beside its panel:

```tsx
{dashboard.open ? (
  <window title="Library" width={1100} height={720} minWidth={760} minHeight={480}
          focus={dashboard.focus} onClose={() => (dashboard.open = false)}>
    <glass-split>...</glass-split>
  </window>
) : null}
```

- Mounting the element opens and focuses the window; unmounting it closes it.
  The close button (Cmd-W) hides the window and fires `close` (`onClose`);
  unmount it there. A new `focus` value, or `el.focus()`, brings the window
  to the front (and back, if it was hidden). `title`, `minWidth`/`minHeight`
  follow later changes; `width`/`height` are the initial content size
  (default 960 x 640, minimum 320 x 240). Outside a replay the frame is
  remembered per title.
- The engine keeps the element out of its parent's layout, painting and hit
  testing (`isDetachedRoot`, `engine/ui/node_model.h`); the target lays its
  children out at the window's content size, relays out on live resize, and
  renders every root -- the main window's and each window's -- in one
  `MacosRenderer::syncRoots` pass. Layout runs only when the tree changed or a
  size did. `<glass-split>` as the child gives the window the native split
  view and toolbar.
- Clicks, wheel and momentum scrolling, text fields and keys work inside the
  window; keys go to the key window. Events bubble through the element's JSX
  ancestors like a React portal, so stop them on `<window>` when an
  ancestor's handler must not see them.
- In a menu bar app the activation policy turns Regular (Dock icon, app menu,
  Cmd-Tab) while any window is open and back to Accessory when the last one
  closes; the panel keeps working, and closes when a window takes the keyboard.
  With the panel hidden, the first visible window's display link drives frames.
  A Dock click shows the windows again.
- `chrome="none"` lets the app draw its own chrome: the children fill the
  whole window under a transparent, untitled title bar with the standard
  buttons hidden; the shadow, rounded corners, edge resizing, Cmd-W/Cmd-M and
  a dark appearance stay. It also applies when changed while open. A
  mouse-down on a `data-window-drag` element (or a descendant with no event
  handler of its own that is not a text field) drags the window with
  `performWindowDragWithEvent`, and a double-click there follows the system's
  title-bar double-click setting. A click on a
  `data-window-action="close"|"minimize"|"zoom"` element does that to its
  window; close goes through the close button's path, so `onClose` fires.
  In a `<glass-split>` window the panes still start below the title bar strip.
- `vw`/`vh` and media queries still resolve against the main window. Each
  `<glass-split>` reads its panes and toolbar once, when its window opens.
- Other native targets compile the element and show nothing; the web
  simulator renders it as an unknown inline element, so guard it with the
  app's platform check.

The replay harness (below) aims a click (`x`/`y` from the window's content
top left), `keyCode`, `wheel` or `text` step at a window with `"window":
"<title>"` (or its 0-based opening index); `expect` then reads only that
window's subtree. `{"kind": "windows", "at", "label"}` logs
`{"windows": [{title, windowNumber, visible, key, width, height, shell,
chrome}], "policy": "regular"|"accessory"}`, `{"kind": "resizeWindow", "at",
"label", "window", "width", "height"}` sets that window's content size, and
`{"kind": "closeWindow", "at", "label", "window"}` clicks its close button. A
window click on a `data-window-action` element performs the action and logs
`{"windowAction": <label>}`. `{"kind": "dragWindow", "at", "label", "window",
"x", "y", "dx", "dy"}` checks that (x,y) is on a `data-window-drag` area
(failing otherwise), moves the window by (dx,dy) points and logs `{"drag":
<label>, "element": <node>}`. `apple/examples/menu-bar-window` is a worked
example with a `replay.json`.

## Host extensions

Native code can own part of the window as a host extension, a rendering
surface for example, by registering itself through
`include/gea_appkit_host.h`. An app can draw through one and mount a gea root
as well: the root's interface is then drawn over the extension's views, which
show wherever the interface paints nothing. That is how a three.js game on
`@geastack/native-webgl-angle` gets its menus and score display from TSX and
CSS. Give the root no background, or a translucent one to dim the scene; an
opaque root background covers the surface. An extension may add views while
the app runs: the interface stays above them.

An extension whose view takes the mouse (a map, say) gets the presses, drags,
right clicks and wheel events where the interface neither paints, scrolls nor
listens for pointers or the wheel, counting the elements around that point
too. Listeners on the document or its body do not count, and do not hear a
press the extension takes. A view that returns nil from `hitTest:`, as the
WebGL surface does, leaves every press to the program. A press that an
extension takes still ends the editing of a text field. Without an extension
all of this is as it was. `main/macos_extension_views.mm` has the rules; which
element takes a press is decided with iOS, in `targets/shared/pointer_claim.cpp`.

## Fonts

The `.ttf` and `.otf` files that `@font-face` rules name go into the app bundle
(`sync-resources.mjs`), with their licenses, and text in a rule's `font-family`
is drawn with that rule's file. The rules can be in the app's stylesheets, in
those it imports from a package, and in those all of these `@import`; the
app's own come first. A font must be in the app's own project or in an installed
package; a rule that names one elsewhere fails the build. When several rules
declare one family, its text is drawn with the file whose own weight is nearest
to `font-weight`, out of those that have the Latin letters (`unicode-range`) and
are upright. A variable font follows `font-weight` and `font-stretch`. iOS reads
the same rules (`targets/shared/font-faces.mjs`), but draws a family with one
file: the regular one.

## Wheel events

A two-finger trackpad scroll or a mouse wheel over a Gea view dispatches a DOM
`wheel` event (`WheelEvent`, `onWheel`) to the node under the pointer, bubbling
through its ancestors like the pointer events:

```tsx
<div onWheel={(e) => {
  if (Math.abs(e.deltaX) > Math.abs(e.deltaY)) e.preventDefault() // a sideways swipe is ours
  if (e.phase === 'ended' || e.momentumPhase === 'ended') settle()
}}>
```

- `deltaX`/`deltaY` are CSS px with the browser's sign: positive `deltaY`
  scrolls toward what is below, positive `deltaX` toward what is to the right
  (a leftward two-finger swipe with natural scrolling). `deltaMode` is always 0.
  A notched mouse wheel reports 10 px per line. `clientX`/`clientY` and the
  modifier keys are filled as for pointer events.
- `phase` / `momentumPhase` (a gea extension; the web has none) carry AppKit's
  gesture phases as `'mayBegin' | 'began' | 'changed' | 'ended' |
  'cancelled'`, or `''` outside that stream: finger-driven events have a
  `phase` and an empty `momentumPhase`, the inertial tail after the fingers
  lift has an empty `phase` and a `momentumPhase`, and a notched mouse wheel
  has neither. A gesture end is therefore observable without a timer; code
  that must also run where there are no phases should debounce.
- Every event of one trackpad gesture, momentum included, targets the node the
  gesture began over (as browsers latch a wheel transaction), even after the
  content scrolled another node under the pointer.
- `preventDefault()` consumes the event: the enclosing `overflow: scroll`
  NSScrollView does not scroll for it. Otherwise the event continues to AppKit
  unchanged, with native momentum and elastic edges. To own a whole gesture,
  decide on its first events and keep preventing until it ends.
- With no `wheel` listener in the tree, scrolling is untouched.

The bridge is an app-wide local scroll-wheel monitor
(`gea::macos::dispatchWheelEvent`, `main/macos_renderer.mm`). The replay
harness (`GEA_MACOS_REPLAY_PLAN`) drives it headlessly with a step
`{"kind": "wheel", "at", "label", "x", "y", "deltaX", "deltaY", "phase",
"momentumPhase"}` (DOM sign convention, whole points as a trackpad reports them;
x/y in window points): it posts a real
scroll-wheel event through the same bridge and, unless a listener prevented
it, on to the view under the point and its scroll view. The replay log records
`{"wheel": <label>, "consumed": true|false}`.

A menu bar app's right-click menu (`MenuBar.setMenu`) is driven the same way
with `{"kind": "statusMenu", "at", "label", "choose"?, "expect"?}`: it logs the
menu the icon would show, `{"statusMenu": <label>, "items": [...]}` (titles,
`(disabled)`, `key:` equivalents, `---` for separators), and with `choose`
picks the item of that title through its own target/action, as a click does.

## Verification stub

Running with `GEA_MACOS_VERIFY_ONCE=1` logs the tree, NSView hierarchy,
fires a press on the first Button node twice, then exits. Useful for
quick regression checks after changes to the renderer.

## What works / what's stubbed

Native: View / Text / Button / Image / Canvas / VirtualList; flex
layout; `white-space: nowrap` with `text-overflow: ellipsis` (on the text or
the element holding it) cut by AppKit with "…" at the box's edge; click + press events; trackpad-momentum scroll; `wheel` events; window resize
(live + final); standard menu bar with Cmd-Q.

Text and borders:

- `letter-spacing` (`normal`, px, em, rem, `calc()`, negative values) is
  resolved by the engine against the element's own font and inherited as that
  length. The text is drawn with the same `NSKernAttributeName` the
  measurement hook (`gea_host_measure_text_with_spacing`, `font_registry.mm`)
  lays it out with, so a spaced run is exactly as wide as its box.
- `text-transform` (uppercase / lowercase / capitalize) and `white-space`
  collapsing are applied to the drawn string by the engine's
  `TextRenderer::prepareText`, the same text the layout measured.
- `border-style: dashed | dotted` from `border`, `border-<side>`,
  `border-style` and `border-<side>-style`, and per-side border widths and
  colours, are stroked by `CAShapeLayer`s (`applyEdgeBorders`,
  `macos_renderer.mm`). Dashes are 3x the border width (at least 4px) with
  equal gaps, dots are width-sized (round from 3px), and the gaps stretch so
  each edge starts and ends on a dash. A uniform border on a rounded box is
  one stroke along the rounded outline; mixed sides on a rounded box are drawn
  as straight edges. `groove`/`ridge`/`inset`/`outset` draw as a flat colour.

Backgrounds: a `radial-gradient()` background image is drawn with its
`background-size`, `background-position`, `background-repeat` and
`background-clip`, from the longhands or the `background` shorthand
(`radial-gradient(circle, #03140a 1px, transparent 1.4px) 0 0 / 14px 14px,
#000` is a 14px dot grid over black). Stops may be px (absolute, as in a
browser) or percent of the radius. `applyBackgroundImage`
(`macos_renderer.mm`) renders one tile with CoreGraphics at the backing scale,
composes the tiles into a sublayer above the background colour and below the
border, inset shadow and children, and rebuilds it only when the gradient,
placement or size changes. Linear-gradient images are not drawn yet.

Audio: `targets/shared/apple_audio.mm` (shared with iOS) backs
`gea::platform::audio` with AVAudioEngine — sample-accurately scheduled,
mixed oscillators on an `AVAudioSourceNode`, plus `playFile`/`playPcm` on
`AVAudioPlayerNode`s. `targets/shared/build-audio-selftest.sh` builds and
runs the measurement harness (offline render, RMS + measured frequency);
`GEA_AUDIO_CAPTURE_RAW=<path>` captures an app run for
`targets/shared/analyze-audio-capture.mjs`.

Also implemented in `main/`: HTTP(S) `fetch` over `NSURLSession`
(`macos_network.mm`), battery level from IOKit power sources and pointer
input as touch (`macos_sensors.cpp`), timers (`macos_timers.mm`), the
microphone behind `getUserMedia({ audio: true })` -- MediaRecorder, Web Audio
sources and streams -- as an AVAudioEngine input tap (`macos_microphone.mm`;
the app's `macos.json` `infoPlist` needs `NSMicrophoneUsageDescription`), and
the `runDeviceCommand` shell escape hatch (`macos_device_control.mm`).

Files: a Mac has no card, so `/sdcard` is the app's own data directory,
`~/Library/Application Support/<app name>`, the folder `Files.dataDirectory()`
returns (on a board both are `/sdcard`). `installStorageProviders()` in
`main/macos_main.mm` registers that mapping with
`gea::platform::storage::setPathProvider`, and every file operation -- `Files`,
the cache-file API, MediaRecorder, `uploadFile`/`downloadFile`, map tiles,
`<audio>` -- resolves its path through `hostPath()`, so an app reads and writes
`/sdcard/...` the same way on both. A file the app ships under `/sdcard` in its
bundle resources stays readable until the app writes its own copy.

One build is one app. `main/macos_main.mm` calls the neutral system-shell
hooks in `host/system.h`: `gea::host::system::start(<app id>)` once launched
(the id comes from the `com.gea.<id>` bundle identifier), and on every tick
`wantsQuit()` (terminate, as for a closed window) and `idle()` (skip drawing
while another app is on screen). With no shell installed they do nothing. A
shell is linked by listing its sources in the app's own `gea.nativeSources`;
the build compiles the app's `nativeSourcePaths` (`.c`, `.cpp`, `.mm`) from
`gea apps inspect`.

Stubbed in `main/macos_sensors.cpp`: the accelerometer/gyroscope (tilt 0,
gravity on Z) and the embedded memory diagnostics (all zeros).
`main/macos_display.mm` keeps the framebuffer display inert because AppKit
draws. `main/` has no WiFi or Bluetooth backend. Code signing with
entitlements and notarisation are not done by the build. A development bundle
is signed with the keychain's first "Apple Development" certificate (or
`GEA_MACOS_SIGN_IDENTITY`; `-` forces ad hoc), so every rebuild keeps the same
code identity and the Bluetooth and microphone permissions granted to the last
one; with no certificate it is signed ad hoc and macOS asks again per build.
