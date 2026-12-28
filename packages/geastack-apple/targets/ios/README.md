# iOS target

Build a Gea JSX app as a native UIKit app.

The app needs `@geastack/apple` and `@geastack/cli` (0.1.110 or later for tvOS)
in its own dependencies and `"ios": true` under `gea.targets` in its
`package.json`; `npx create-geastack my-app --targets ios` sets up all three,
and for an existing app:

```bash
npm install @geastack/apple
npm install --save-dev @geastack/cli
```

From the app folder, the CLI drives this target:

```bash
npx gea build --target ios                 # simulator .app, no launch
npx gea build --target ios --mode device   # unsigned iphoneos .app
npx gea run --target ios                   # build, install and launch on a simulator
npx gea run --target ios --mode device     # build, sign, install and launch on an iPhone
```

The CLI runs `build-ios.sh <app-id> <simulator|device> [tvos]` from the
installed package, with `GEA_IOS_SKIP_LAUNCH=1` for `gea build` and the app's
build configuration from `gea.targets.ios`. The script can also be run
directly from the app folder; it then installs and launches the app after
building unless `GEA_IOS_SKIP_LAUNCH=1` is set, and does not apply the
`gea.targets.ios.build` settings:

```bash
GEA_IOS_SKIP_LAUNCH=1 node_modules/@geastack/apple/targets/ios/build-ios.sh <app-id> simulator
```

The script resolves `@geastack/core`, `@geastack/compiler`, the apple-native
geatsc plugin and `@geastack/cli` by walking up `node_modules` from the app
folder, so it works on a hoisted npm install and on a linked checkout alike.

The simulator path auto-picks an available iPhone simulator. Set
`GEA_IOS_SIMULATOR_UDID` to force a specific device. By default, the script
also opens Simulator.app for the selected device; set
`GEA_IOS_OPEN_SIMULATOR=0` to leave the simulator GUI alone. A simulator
build compiles for this Mac's architecture only (arm64 on Apple Silicon), so
it links against native libraries that ship that one slice.

For an attached iPhone, the script uses Xcode's last selected development
team when it can find one. You can also set your Apple development team
explicitly:

```bash
GEA_IOS_DEVELOPMENT_TEAM=ABCDE12345 npx gea run --target ios --mode device
```

To see the automatically detected team id:

```bash
node node_modules/@geastack/apple/targets/ios/detect-development-team.mjs
```

Signed device builds auto-pick an attached iPhone with Developer Mode enabled,
install the app with `devicectl`, and launch it in the foreground. Set
`GEA_IOS_DEVICE_ID` to force a specific device. Signed device builds allow
Xcode to create or update provisioning profiles by default. Disable that with
`GEA_IOS_ALLOW_PROVISIONING_UPDATES=0`.

To only verify that the app compiles for the iPhone device SDK, skip launch
without a development team:

```bash
npx gea build --target ios --mode device
```

The Xcode project is generated under
`<app>/dist/ios/<app-id>/GeaIos.xcodeproj`. Open it after running the script
if you want to inspect signing or launch through Xcode. Do not hand-edit it as
the source of truth.

## Info.plist keys

Usage descriptions and other per-app keys go in `ios.json` (`tvos.json` for
tvOS) next to the app's `package.json`. Its `infoPlist` object is merged over
the generated `Info.plist`, as with `macos.json`. An app that uses
`bluetooth.central` needs `NSBluetoothAlwaysUsageDescription`:

```json
{
  "infoPlist": {
    "NSBluetoothAlwaysUsageDescription": "Connects to your heart-rate strap."
  }
}
```

## Fonts

A `.ttf` or `.otf` file that an `@font-face` rule names goes into the app
bundle, and text in that rule's `font-family` is drawn with that file. The
rule can be in a stylesheet of the app, in one the app imports from a package,
or in one that either of them loads with a CSS `@import`, with a `url()`
relative to the stylesheet. Other formats in its `src`
list, a `.woff2` for one, are passed over. Up to `@geastack/core` 0.1.98 the
framework knows only the families of the app's own stylesheets, and there a
rule must name the `.ttf` or `.otf` first in `src`, in a path without
percent-encoding. A family is drawn with its own rule's file even when several
files share one family name inside (a file per weight): give each rule its own
`font-family`. When several rules declare one family, a single file draws all
of its text: the one closest to normal weight and style, among those whose
`unicode-range` has the Latin letters (a bold file with Latin wins over a
regular one without). A variable font is drawn at its normal weight, 400. A font
must be in the app's own project or in an installed package; a rule that names
one elsewhere fails the build. The license beside a font (`Inter-OFL.txt`
for `Inter-Bold.ttf`, `OFL.txt`, `LICENSE.txt` or `LICENSE`) is bundled as
`<font file>.license.txt`. Font files in the app's `assets/fonts` folder are
bundled too, and a family no rule declares is looked up by name among them and
the system's fonts.

## Local notifications

`LocalNotifications` from `@geastack/core` is backed on iOS (and macOS) by
`@geastack/host`'s `host/local_notifications_apple.mm`, a
UNUserNotificationCenter driver the generated project compiles from
`GEA_HOST_DIR`. It needs no Info.plist key or entitlement: the app asks with
`LocalNotifications.requestPermission()`, and banners also show while the app
is in the foreground, so its own notifications reach Notification Center.
tvOS keeps the unsupported driver.

## tvOS

Apps that declare `gea.targets.tvos` can use the shared UIKit host on tvOS 17
or later. Install the tvOS platform in Xcode's Components settings. The app
needs the same `@geastack/apple` and `@geastack/cli` dependencies as on iOS
(the `three-tvos` example lists both). From the app folder, run it on an Apple
TV simulator:

```sh
npx gea run --target tvos
```

For a physical Apple TV, pair it with Xcode over the local network and use an
Apple development team configured for the device:

```sh
GEA_IOS_DEVELOPMENT_TEAM=ABCDE12345 npx gea run --target tvos --mode device
```

Use `gea build` with the same options to generate the Xcode project and build
without launching. Outputs are under the app's `dist/tvos`.

The tvOS icon is a layered picture, not the iOS icon set. The build makes it
from the app's icon (`icons/icon-source.png`): flat, the icon centred on the
colour near its corner, with the top shelf pictures drawn the same way. For the
Home screen's parallax, draw the layers in `icons/tvos/`: `front.png`, an
optional `middle.png` and `back.png`, each 1280x768 (or the same 5:3 shape),
and optionally `top-shelf.png` (1920x720) and `top-shelf-wide.png` (2320x720).
This needs `@geastack/cli` 0.1.144 or later; an older one builds the app
without an icon. The UIKit build
script shares its signing, device selection, and simulator overrides with iOS.

An app can pin the resolution it renders at, for example 4K on Apple TV, with
`gea.targets.tvos.build.display` (`gea.targets.ios.build.display` on iOS):

```json
"tvos": { "build": { "display": { "width": 3840, "height": 2160 } } }
```

Set both or neither. Per-target native code goes under `gea.targets.<ios|tvos>`:
`nativeSources`, `nativeLibraries` (static archives), `frameworks` (system
frameworks), `nativeIncludeDirectories`, `nativeResources` (directories copied
into the bundle) and `tsconfig` (the TypeScript project the compiler reads).
Native code can own part of the window as a host extension, a rendering
surface for example, by registering itself through `main/gea_uikit_host.h`.

An app can draw through a host extension and mount a gea root as well: the
root's interface is then drawn over the extension's surface, which shows
wherever the interface paints nothing. That is how a three.js game on
`@geastack/native-webgl-angle` gets its menus and score display from TSX and
CSS. Give the root no background, or a translucent one to dim the scene; an
opaque root background covers the surface. While no root is mounted the
surface has the window to itself, as before. A background, border or text
colour with alpha (`rgba(...)`) is drawn translucent. Gradients are not drawn:
a background that is only a gradient shows as one flat colour, and so does text
that a gradient fills (`background-clip: text`).

On an iPhone the surface fills the screen and the interface is laid out in the
safe area; the background colour of the root, and of an overlay as large as the
root, continues to the screen's edges. An extension whose view takes touches (a
map, say) gets those that land where the interface neither paints, scrolls nor
listens for pointers, counting the elements around that point too. Listeners on
the document or its body do not count, and do not hear a touch the extension
takes. A view with `userInteractionEnabled` off, as the WebGL surface has, leaves every
touch to the program. A tap that an extension takes still moves the focus out
of a text field, which closes the keyboard. An extension may add views later
too: the interface stays above them.

### tvOS: reading the Siri Remote

An app that mounts a gea root gets the remote as key events: the arrows,
Enter for Select, Escape for Back. An app that draws for itself (a WebGL game
through a host extension) reads it from `main/gea_tv_remote.h`, once a frame;
one that also mounts a root for its interface gets both, the key events for
the interface and the header's state for play. The header reports which
buttons are held, how many times each went down since it last asked, the
touch surface's position, and whether the app or tvOS has the Back button.
Back belongs to the app at
launch; Apple expects Back on an app's first screen to return to the Home
screen, so give it to tvOS there with `gea_tv_remote_take_back(0)` and take it
back for play.

An app exposes them to TypeScript with a compiler plugin of its own, as for
any of its native code (see [App native code](#app-native-code) below). For
example, `<app>/tvos/geatsc-native-plugin.mjs`:

```js
import { noPluginCapabilities } from '@geastack/compiler/plugin'

const functions = [
  ['tvRemotePressed', 'gea_tv_remote_pressed', 'double', 'double button'],
  ['tvRemotePresses', 'gea_tv_remote_presses', 'double', 'double button'],
  ['tvRemoteAxis', 'gea_tv_remote_axis', 'double', 'double axis'],
  ['tvRemoteConnected', 'gea_tv_remote_connected', 'double', 'void'],
  ['tvRemoteTakeBack', 'gea_tv_remote_take_back', 'void', 'double take'],
]

export default {
  name: 'my-app-tv-remote',
  instantiate: () => ({
    producers: () => [],
    lower: () => false,
    capabilities: {
      ...noPluginCapabilities,
      hostFunctions: new Map(functions.map(([ts, c]) => [ts, c])),
      hostPreambles: new Map(functions.map(([, c, ret, args]) => [c, [`extern "C" ${ret} ${c}(${args});`]])),
    },
  }),
}
```

```ts
declare function tvRemotePresses(button: number): number
declare function tvRemoteTakeBack(take: number): void

const SELECT = 4 // GEA_TV_REMOTE_SELECT, see gea_tv_remote.h
if (tvRemotePresses(SELECT) > 0) startGame()
```

On a device the remote is read through GameController; in the simulator,
where the remote is not a game controller, through UIKit presses. A game
controller's D-pad, A, X and Menu buttons report on the same channels; the
axes come from the first device GameController lists (a controller's left
stick or the remote's touch surface). Its other buttons, triggers and right
stick are not reported: read those with GameController in the app's own
native code.

## App native code

An app calls its own native code (C, C++, Objective-C or Objective-C++) from
TypeScript through a compiler plugin of its own. This works on iOS, tvOS and
watchOS. The plugin maps a function the TypeScript declares to a C++ function
and gives the C++ declaration the generated code needs. The native source
defines it.

The build passes the compiler these plugins, in this order:

1. the plugins of the app's packages (a package exporting `./geatsc-plugin`,
   or the app's own root `geatsc-plugin.mjs` in their place). `gea build` and
   `gea run` find these; running a target's build script directly skips them;
2. every file listed in `gea.compilerPlugins` in the app's `package.json`.
   Each must lead to a file inside the app, through a symlink only if its
   target is inside the app too; the build stops on an absolute path, a path
   outside the app or a missing file;
3. `<app>/<ios|tvos|watchos>/geatsc-native-plugin.mjs`, if present, for that
   target only. An app kept in a folder named after its target (`tvos`, say)
   can put it at the app's root instead.

The compiler's built-in plugins come before all of these. Some packages'
plugins, `@geastack/native-webgl-angle`'s among them, are replaced by a
built-in one, so they sit there and not in step 1.

When two plugins map the same TypeScript name, the later one wins. Lowering
works the other way: the first plugin that handles an operation lowers it.
The compiler loads a file named twice (or through a symlink) once, but refuses
two different files that give their plugin the same `name`. So list a plugin
in one place only: a `geatsc-native-plugin.mjs` that re-exports a
`gea.compilerPlugins` file fails the build.

Plugins apply to the app's main program only. Code in a worker or an audio
worklet cannot call the app's native functions.

The build compiles every `.c`, `.cc`, `.cpp`, `.m` and `.mm` file in
`<app>/<ios|tvos|watchos>/` and its subfolders, so put an app's native sources
there. It skips symlinks, to files and to folders alike. An app kept in a
folder named after its target still keeps its sources in a subfolder of that
name (`tvos/tvos/`, say). On iOS and tvOS, `gea.nativeSources` and
`gea.targets.<ios|tvos>.nativeSources` add more; watchOS reads neither of
those, nor `gea.targets.watchos.nativeSources`.

Values cross as follows:

| TypeScript | C++ parameter | C++ result |
|---|---|---|
| `number` | `double` | `double` |
| `boolean` | `bool` | `bool` |
| `string` | `std::string` (UTF-8) | `std::string` (UTF-8) |
| `Uint8Array` | `std::vector<std::uint8_t>` (a copy of the view's bytes) | `std::vector<std::uint8_t>` (becomes a new `Uint8Array`) |
| no result | | `void` |

A string may hold any character, NUL included, so read it with `data()` and
`size()` rather than `c_str()`. A string holding an unpaired surrogate arrives
as bytes that are not valid UTF-8.

Tag every function that takes a typed array with
`/** @gea-host-no-property-writes */` on its declaration. Without the tag the
compiler assumes the native code may change any object an argument leads to,
the built-in `Object` included. A program that also calls `Object.assign`, as
three.js does, then gets no certificate and the build stops. The tag states
that the function changes no property of any JavaScript object; it may still
keep the bytes it was given. A function whose arguments are all numbers or
booleans needs no tag.

Give C linkage (`extern "C"`) only to functions that take and return numbers
and booleans, and declare those in the plugin with `extern "C"`. Declare and
define the others as ordinary C++. A function written in C or Objective-C
(`.c`, `.m`) has C linkage, so it can only take and return numbers and
booleans (`bool` from `<stdbool.h>`).

`package.json`:

```json
"gea": { "compilerPlugins": ["native/plugin.mjs"] }
```

`native/plugin.mjs`:

```js
import { inertPluginInstance } from '@geastack/compiler/plugin'

// [name in TypeScript, C++ function, its C++ declaration]
const functions = [
  ['scoresLoad', 'app_scores_load', 'std::vector<std::uint8_t> app_scores_load(std::string key);'],
  ['scoresSave', 'app_scores_save', 'bool app_scores_save(std::string key, std::vector<std::uint8_t> bytes);'],
  ['deviceName', 'app_device_name', 'std::string app_device_name();'],
  ['remoteAxis', 'app_remote_axis', 'extern "C" double app_remote_axis(double axis);'],
]

export default {
  name: 'my-app-native',
  instantiate: () => ({
    ...inertPluginInstance,
    capabilities: {
      ...inertPluginInstance.capabilities,
      hostFunctions: new Map(functions.map(([ts, cpp]) => [ts, cpp])),
      hostPreambles: new Map(
        functions.map(([, cpp, declaration]) => [
          cpp,
          ['#include <cstdint>', '#include <string>', '#include <vector>', declaration],
        ]),
      ),
    },
  }),
}
```

In TypeScript, declare each function and call it:

```ts
declare function scoresLoad(key: string): Uint8Array
/** @gea-host-no-property-writes */
declare function scoresSave(key: string, bytes: Uint8Array): boolean
declare function deviceName(): string

const best = scoresLoad('best')
const next = new Uint8Array(best.length + 1)
next.set(best)
next[best.length] = 42
scoresSave('best', next)
```

`tvos/scores.mm` (on watchOS, `UIDevice` is not available: take the name from
`WKInterfaceDevice.currentDevice.name` in `<WatchKit/WatchKit.h>`):

```objc
#import <UIKit/UIKit.h>
#include <cstdint>
#include <string>
#include <vector>

static NSString *app_key(const std::string &key) {
  return [[NSString alloc] initWithBytes:key.data() length:key.size() encoding:NSUTF8StringEncoding];
}

std::vector<std::uint8_t> app_scores_load(std::string key) {
  NSString *name = app_key(key);
  NSData *data = name ? [NSUserDefaults.standardUserDefaults dataForKey:name] : nil;
  auto *bytes = static_cast<const std::uint8_t *>(data.bytes);
  return std::vector<std::uint8_t>(bytes, bytes + data.length);
}

bool app_scores_save(std::string key, std::vector<std::uint8_t> bytes) {
  NSString *name = app_key(key);
  if (!name) return false;
  NSData *data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
  [NSUserDefaults.standardUserDefaults setObject:data forKey:name];
  return true;
}

std::string app_device_name() {
  return UIDevice.currentDevice.name.UTF8String;
}

extern "C" double app_remote_axis(double axis) {
  return axis;
}
```

Every function the compiled program mentions must be defined, or the link
fails. That includes a call in a branch that never runs and a function passed
as a value. A function the plugin maps but the program never mentions needs no
definition. So when code shared between targets calls a function, define it
on every target that compiles that code.

Do not define functions a package already declares for its own host, such as
`gea_three_*` from `@geastack/native-webgl-angle`: the package may define them
in a later release and the link will then fail with a duplicate symbol. One of
those has no definition in the package (as of `@geastack/native-webgl-angle`
0.1.30): `gea_three_gamepad_state`, behind `nativeGamepadState`. An app that
calls `nativeGamepadState` defines it, with C linkage:
`extern "C" double gea_three_gamepad_state(double channel)`.
