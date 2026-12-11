#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
IOS_DIR="$ROOT_DIR/targets/ios"

# The project is the directory this script was started in -- `gea build
# --target ios` spawns it with the app's own folder as cwd, and a direct run is
# made from the app folder. Captured once, before anything can move. Every
# nested `gea` call inherits the same cwd and resolves the same project, so
# none carry --project.
BUILD_INVOCATION_CWD="$(pwd -P)"

# Resolve the gea framework through npm plus the shared manifest, the same way
# build-macos.sh does. `apple` is a native npm package whose @geastack/* deps
# npm HOISTS to the app's node_modules, one or more levels above this package,
# while a linked checkout has them under its own. Looking one level below this
# package -- what this script did before -- finds nothing in either installed
# layout, so walk the node_modules chain from the app first, then from here.
resolve_gea_package_from() {
  node -e '
const fs = require("node:fs")
const path = require("node:path")
let dir = process.argv[1]
while (true) {
  const candidate = path.join(dir, "node_modules", process.argv[2])
  if (fs.existsSync(path.join(candidate, "package.json"))) {
    process.stdout.write(fs.realpathSync(candidate))
    break
  }
  const parent = path.dirname(dir)
  if (parent === dir) break
  dir = parent
}
' "$1" "$2" 2>/dev/null || true
}
resolve_gea_package() {
  local start found
  for start in "${2:-$BUILD_INVOCATION_CWD}" "${2:-$ROOT_DIR}"; do
    found="$(resolve_gea_package_from "$start" "$1")"
    if [[ -n "$found" ]]; then
      printf '%s' "$found"
      return 0
    fi
  done
}
GEA_CORE="${GEA_CORE:-$(resolve_gea_package @geastack/core)}"
[ -n "$GEA_CORE" ] && [ -f "$GEA_CORE/package.json" ] || { echo "Cannot resolve @geastack/core from $BUILD_INVOCATION_CWD — add @geastack/apple to the app's dependencies and run 'npm install' there" >&2; exit 1; }
GEA_COMPILER="$(resolve_gea_package @geastack/compiler)"
[ -n "$GEA_COMPILER" ] && [ -f "$GEA_COMPILER/package.json" ] || { echo "Cannot resolve @geastack/compiler from $BUILD_INVOCATION_CWD — add @geastack/apple to the app's dependencies and run 'npm install' there" >&2; exit 1; }
# An app that installs @geastack/apple gets the plugin from node_modules; inside
# this repository it is a sibling package that nothing links, so name it there.
GEA_APPLE_NATIVE_PLUGIN="$(resolve_gea_package @geastack/geatsc-plugin-apple-native)"
if [[ -z "$GEA_APPLE_NATIVE_PLUGIN" && -d "$ROOT_DIR/../geatsc-plugin-apple-native" ]]; then
  GEA_APPLE_NATIVE_PLUGIN="$(cd "$ROOT_DIR/../geatsc-plugin-apple-native" && pwd)"
fi
[ -n "$GEA_APPLE_NATIVE_PLUGIN" ] && [ -f "$GEA_APPLE_NATIVE_PLUGIN/dist/index.js" ] || { echo "Cannot resolve @geastack/geatsc-plugin-apple-native from $BUILD_INVOCATION_CWD" >&2; exit 1; }
GEA_HOST_DIR="${GEA_HOST_DIR:-$GEA_CORE/../host}"
GEA_ENGINE_DIR="${GEA_ENGINE_DIR:-$GEA_CORE/../engine}"
GEA_ELEMENTS_DIR="${GEA_ELEMENTS_DIR:-$GEA_CORE/../elements}"
# The source manifest reads these from the ENVIRONMENT: gea_sources.sh is a
# front end for gea_sources.mjs, which runs as a child process. A plain shell
# variable never reaches it and it reports "<name> unset" while the include
# roots come back empty.
export GEA_CORE GEA_HOST_DIR GEA_ENGINE_DIR GEA_ELEMENTS_DIR
# This script IS @geastack/apple, so the generator must bind against this
# working copy rather than whatever installed copy it would resolve from the app.
export GEA_APPLE_ROOT="$ROOT_DIR"
# Prefer an explicit override, then the package the app installed, then gea on PATH.
GEA_CLI="${GEA_CLI_BIN:-}"
if [[ -z "$GEA_CLI" ]]; then
  GEA_CLI="$(node -e 'process.stdout.write(require("path").join(process.argv[1], "bin", "gea.mjs"))' "$(resolve_gea_package @geastack/cli)" 2>/dev/null || true)"
  if [[ ! -f "$GEA_CLI" ]]; then
    GEA_CLI="$(command -v gea || true)"
  fi
fi
[ -n "$GEA_CLI" ] && [ -f "$GEA_CLI" ] || { echo "Cannot locate GeaStack CLI — set GEA_CLI_BIN to gea.mjs, install @geastack/cli locally, or add gea to PATH" >&2; exit 1; }

# Framework sources/includes from the shared manifest (iOS keeps camera — ios_camera.mm
# provides it — but has no OTA/diagnostics services or single-app runtime
# shell, so exclude those). generate-xcode-project.mjs consumes these.
# shellcheck source=/dev/null
source "$GEA_CORE/gea_sources.sh"
export GEA_FW_CXX_SOURCES="$(gea_fw_cxx_sources | grep -vE "/(runtime|services/[a-z_]+)\.cpp\$")"
export GEA_FW_C_SOURCES="$(gea_fw_c_sources)"
export GEA_FW_INCLUDE_DIRS="$(gea_fw_include_flags | sed "s/^-I//")"
# The Objective-C++ host backends (CoreBluetooth central, Security P-256,
# AudioToolbox Opus, the data directory). ios_websocket.mm already includes
# websocket_apple.mm, so it is left out here.
export GEA_FW_OBJCXX_SOURCES="$(gea_fw_objcxx_sources | grep -v "/websocket_apple\.mm$")"
# A single app never compiles, includes or links GeaOS. GEA_GEAOS=1 requests a
# GeaOS build: generate-xcode-project.mjs then adds these sources and include
# roots, GEA_GEAOS=1 and the iOS GeaOS app host (main/ios_app_platform.mm).
GEA_GEAOS_CXX_SOURCES=""
GEA_GEAOS_INCLUDE_DIRS=""
if [[ "${GEA_GEAOS:-0}" == "1" ]]; then
  GEA_GEAOS_PACKAGE_DIR="${GEA_GEAOS_PACKAGE_DIR:-$GEA_CORE/../geaos}"
  [[ -f "$GEA_GEAOS_PACKAGE_DIR/geaos.h" ]] || { echo "GEA_GEAOS=1 but no @geastack/geaos at $GEA_GEAOS_PACKAGE_DIR (set GEA_GEAOS_PACKAGE_DIR)" >&2; exit 1; }
  export GEA_GEAOS_PACKAGE_DIR
  GEA_GEAOS_CXX_SOURCES="$(gea_geaos_cxx_sources)"
  GEA_GEAOS_INCLUDE_DIRS="$(gea_geaos_include_flags | sed "s/^-I//")"
fi
export GEA_GEAOS_CXX_SOURCES GEA_GEAOS_INCLUDE_DIRS
APP_ID="${1:-bouncing-balls-jsx}"
DESTINATION="${2:-simulator}"
export GEA_APPLE_UIKIT_PLATFORM="${3:-ios}"
PLATFORM_NAME=iOS
DEVICE_NAME=iPhone
SIMULATOR_SDK=iphonesimulator
DEVICE_SDK=iphoneos
FONT_WIDTHS=750,828,1125,1170,1290
if [[ "$GEA_APPLE_UIKIT_PLATFORM" == tvos ]]; then
  PLATFORM_NAME=tvOS
  DEVICE_NAME="Apple TV"
  SIMULATOR_SDK=appletvsimulator
  DEVICE_SDK=appletvos
  FONT_WIDTHS=1920,3840
fi

if [[ "$DESTINATION" != "simulator" && "$DESTINATION" != "device" ]] ||
   [[ "$GEA_APPLE_UIKIT_PLATFORM" != ios && "$GEA_APPLE_UIKIT_PLATFORM" != tvos ]]; then
  echo "usage: targets/ios/build-ios.sh [app-id] [simulator|device] [ios|tvos]" >&2
  exit 2
fi

APP_INFO="$(node "$GEA_CLI" apps inspect "$APP_ID" --format shell)" || {
  echo "Unknown app id: $APP_ID" >&2
  exit 1
}

IFS=$'\t' read -r APP_ROOT APP_ENTRY APP_RUNTIME APP_DISPLAY_NAME <<< "$APP_INFO"
if [[ "$APP_RUNTIME" != "gea" ]]; then
  echo "$PLATFORM_NAME target only supports runtime=gea apps for now: $APP_ID is runtime=$APP_RUNTIME" >&2
  exit 1
fi
APP_NAME="$(node -e "
  const raw = process.argv[1] || process.argv[2];
  console.log(raw.replace(/(^|[-_\\s])([a-z])/g, (_, p, c) => c.toUpperCase()).replace(/[-_\\s]+/g, ''));
" "$APP_DISPLAY_NAME" "$APP_ID")"
BUNDLE_ID="${GEA_IOS_BUNDLE_IDENTIFIER:-com.gea.${APP_ID//[^A-Za-z0-9]/-}}"
# Build output belongs to the PROJECT being built, never to this package.
# IOS_DIR lives inside @geastack/apple, which for an app that installs the
# package means node_modules -- a directory nobody opens and npm wipes on the
# next install. The invocation directory is the app the CLI resolved, so output
# sources, the Xcode project and DerivedData land next to the app's source.
# GEA_IOS_OUTPUT_DIR overrides the root for a caller that wants it elsewhere.
IOS_OUTPUT_ROOT="${GEA_IOS_OUTPUT_DIR:-$BUILD_INVOCATION_CWD/dist/$GEA_APPLE_UIKIT_PLATFORM}"
case "$IOS_OUTPUT_ROOT" in
  /*) ;;
  *) IOS_OUTPUT_ROOT="$(pwd -P)/$IOS_OUTPUT_ROOT" ;;
esac
GENERATED_DIR="$IOS_OUTPUT_ROOT/.generated/$APP_ID"
PROJECT_PATH="$IOS_OUTPUT_ROOT/$APP_ID/GeaIos.xcodeproj"
DERIVED_DATA="$IOS_OUTPUT_ROOT/.derived-data/$APP_ID-$DESTINATION"
CONFIGURATION="${GEA_IOS_CONFIGURATION:-Debug}"
SKIP_LAUNCH="${GEA_IOS_SKIP_LAUNCH:-0}"

mkdir -p "$GENERATED_DIR"

build_font_args=(
  --font-device-pixel-ratio "${GEA_IOS_FONT_DEVICE_PIXEL_RATIOS:-2,3}"
  --font-viewport-width "${GEA_IOS_FONT_VIEWPORT_WIDTHS:-$FONT_WIDTHS}"
)

generate_app() {
  local app_id="$1"
  local out_dir="$2"
  local info
  local root
  local entry
  local runtime
  info="$(node "$GEA_CLI" apps inspect "$app_id" --format shell)" || return 1
  IFS=$'\t' read -r root entry runtime _name <<< "$info"
  if [[ "$runtime" != "gea" ]]; then
    echo "$PLATFORM_NAME target only supports runtime=gea apps: $app_id is runtime=$runtime" >&2
    return 1
  fi
  local args=(
    # Which platform's SDK the bridge metadata describes. It defaults to the
    # empty string, meaning "no platform filter", and the filter is not
    # cosmetic: `writeAppleNativeMetadata` strips the off-platform frameworks'
    # functions and members, so an unfiltered metadata declares AppKit's
    # `installRootView` alongside UIKit's in an iOS app's bridge -- a free
    # function no iOS target defines. `build-macos.sh` passes `macos` for the
    # same reason; iOS was simply never given its half.
    --apple-platform ios
    # The plugin is resolved above the way build-macos.sh resolves it: from the
    # app's node_modules, or the sibling package inside this repository.
    --geatsc-apple-native-plugin "$GEA_APPLE_NATIVE_PLUGIN/dist/index.js"
    --app-dir "$root"
    --entry "$entry"
    --out-dir "$out_dir"
    "${build_font_args[@]}"
  )
  local plugin_paths
  local plugin_path
  plugin_paths="$(node "$GEA_CLI" apps inspect "$app_id" --json | node -e '
    const app = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    for (const plugin of app.compilerPlugins || [])
      console.log(require("node:path").resolve(app.root, plugin));
  ')" || return 1
  while IFS= read -r plugin_path; do
    [[ -z "$plugin_path" ]] || args+=(--extra-geatsc-plugin "$plugin_path")
  done <<< "$plugin_paths"
  # gea.targets.<ios|tvos>.tsconfig: the TypeScript project the compiler reads
  # the program under, as build-windows.mjs passes it. Without it the compiler
  # takes the project nearest the staged entry, and an app that maps modules
  # through `paths` (a three.js app's barrel) is read with those modules untyped.
  local project
  project="$(node "$GEA_CLI" apps inspect "$app_id" --json | node -e '
    const app = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    const tsconfig = app.targetConfig?.[process.argv[1]]?.tsconfig;
    if (tsconfig) console.log(require("node:path").resolve(app.root, tsconfig));
  ' "$GEA_APPLE_UIKIT_PLATFORM")" || return 1
  [[ -z "$project" ]] || args+=(--project "$project")
  # The compiler plugins this app's packages ship, resolved by `gea build`
  # (src/macos/adapter.mjs) exactly as for macOS -- a three.js app's WebGL
  # lowering arrives this way.
  if [[ -n "${GEA_EXTRA_GEATSC_PLUGINS:-}" ]]; then
    while IFS= read -r plugin_path; do
      [[ -z "$plugin_path" ]] || args+=(--extra-geatsc-plugin "$plugin_path")
    done <<< "${GEA_EXTRA_GEATSC_PLUGINS//:/$'\n'}"
  fi
  # <app>/<ios|tvos>/geatsc-native-plugin.mjs, or the app's own root when the
  # app already is that folder (an app kept under a tvos/ directory).
  local native_plugin="$root/$GEA_APPLE_UIKIT_PLATFORM/geatsc-native-plugin.mjs"
  if [[ ! -f "$native_plugin" && "$(basename "$root")" == "$GEA_APPLE_UIKIT_PLATFORM" ]]; then
    native_plugin="$root/geatsc-native-plugin.mjs"
  fi
  if [[ -f "$native_plugin" ]]; then
    args+=(--extra-geatsc-plugin "$native_plugin")
  fi
  node "$GEA_CORE/scripts/build-gea-vite-geatsc.mjs" "${args[@]}"
}

pick_simulator_device() {
  local devices_json
  devices_json="$(xcrun simctl list devices available --json 2>/dev/null || true)"
  if [[ -z "$devices_json" ]]; then
    return 0
  fi
  node -e "
    const fs = require('fs');
    const input = fs.readFileSync(0, 'utf8');
    if (!input.trim()) process.exit(0);
    const data = JSON.parse(input);
    const devices = Object.entries(data.devices || {}).filter(([runtime]) => runtime.includes('.' + process.argv[1] + '-')).flatMap(([, list]) => list);
    const matching = devices.filter((d) => d.isAvailable && d.deviceTypeIdentifier?.includes(process.argv[2]));
    const booted = matching.find((d) => d.state === 'Booted');
    const preferred = booted || matching.find((d) => d.deviceTypeIdentifier?.endsWith('-4K')) || matching[matching.length - 1];
    if (preferred) console.log(preferred.udid);
  " "$PLATFORM_NAME" "${DEVICE_NAME// /-}" <<< "$devices_json"
}

# Build an xcodebuild -destination string for a simulator UDID using its
# name + OS version. The "name=…,OS=…" form is resolved directly by xcodebuild,
# unlike "id=<udid>", which must match the scheme's destination enumeration —
# and that enumeration is intermittently empty when a connected real iPhone
# lacks its device-support platform, making id-matching flaky.
sim_destination_for_udid() {
  local udid="$1"
  local devices_json
  devices_json="$(xcrun simctl list devices available --json 2>/dev/null || true)"
  [[ -z "$devices_json" ]] && return 0
  node -e "
    const data = JSON.parse(require('fs').readFileSync(0, 'utf8'));
    const want = process.argv[1];
    for (const [runtime, list] of Object.entries(data.devices || {})) {
      for (const d of list) {
        if (d.udid === want) {
          const m = runtime.match(/iOS-(\d+)-(\d+)/);
          const os = m ? m[1] + '.' + m[2] : '';
          process.stdout.write('platform=iOS Simulator,name=' + d.name + (os ? ',OS=' + os : ''));
          process.exit(0);
        }
      }
    }
  " "$udid" <<< "$devices_json"
}

show_simulator_device() {
  local udid="$1"
  if [[ "${GEA_IOS_OPEN_SIMULATOR:-1}" != "1" ]]; then
    return 0
  fi
  # Only a convenience: the device boots, installs and launches without the
  # GUI. Xcode 27 replaced Simulator.app with DeviceHub.app (bundle id
  # com.apple.dt.Devices), which shows every booted simulator.
  /usr/bin/open -a Simulator --args -CurrentDeviceUDID "$udid" 2>/dev/null ||
    /usr/bin/open -b com.apple.dt.Devices 2>/dev/null ||
    echo "Could not open Simulator.app or DeviceHub.app; the simulator runs without a window." >&2
}

pick_device() {
  local output_json
  output_json="$(mktemp "${TMPDIR:-/tmp}/gea-ios-devices.XXXXXX")"
  if ! xcrun devicectl list devices --timeout "${GEA_IOS_DEVICECTL_TIMEOUT:-30}" --json-output "$output_json" >/dev/null; then
    rm -f "$output_json"
    return 0
  fi
  node -e "
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync(process.argv[1], 'utf8'));
    const devices = data.result?.devices || [];
    const usable = devices.filter((device) => {
      const hardware = device.hardwareProperties || {};
      const connection = device.connectionProperties || {};
      if (process.argv[2] === 'tvOS') {
        return hardware.platform === 'tvOS' &&
          hardware.reality !== 'simulated' &&
          connection.pairingState === 'paired';
      }
      const props = device.deviceProperties || {};
      const capabilities = device.capabilities || [];
      const features = new Set(capabilities.map((capability) => capability.featureIdentifier));
      return hardware.platform === process.argv[2] &&
        hardware.deviceType === 'iPhone' &&
        props.developerModeStatus === 'enabled' &&
        connection.tunnelState === 'connected' &&
        features.has('com.apple.coredevice.feature.installapp') &&
        features.has('com.apple.coredevice.feature.launchapplication');
    });
    usable.sort((a, b) => {
      const aConnected = a.connectionProperties?.tunnelState === 'connected';
      const bConnected = b.connectionProperties?.tunnelState === 'connected';
      if (aConnected !== bConnected) return Number(aConnected) - Number(bConnected);
      const aDate = Date.parse(a.connectionProperties?.lastConnectionDate || '') || 0;
      const bDate = Date.parse(b.connectionProperties?.lastConnectionDate || '') || 0;
      return aDate - bDate;
    });
    const picked = usable[usable.length - 1];
    if (picked) console.log(picked.identifier || picked.hardwareProperties?.udid || picked.deviceProperties?.name || '');
  " "$output_json" "$PLATFORM_NAME"
  rm -f "$output_json"
}

generate_app "$APP_ID" "$GENERATED_DIR"

if [[ ! -f "$GENERATED_DIR/gea_runtime.cpp" ]]; then
  echo "#include \"$GEA_COMPILER/dist/targets/cpp/runtime/runtime.cpp\"" > "$GENERATED_DIR/gea_runtime.cpp"
fi

GEA_CLI_BIN="$GEA_CLI" node "$IOS_DIR/generate-xcode-project.mjs" \
  --app-id "$APP_ID" \
  --app-name "$APP_NAME" \
  --bundle-id "$BUNDLE_ID" \
  --generated-dir "$GENERATED_DIR" \
  --project-path "$PROJECT_PATH" \
  --destination "$DESTINATION"

SDK="$SIMULATOR_SDK"
SIMULATOR_DEVICE_ID="${GEA_IOS_SIMULATOR_UDID:-}"
XCODE_DESTINATION="${GEA_IOS_SIMULATOR_DESTINATION:-generic/platform=$PLATFORM_NAME Simulator}"
if [[ "$DESTINATION" == "simulator" && "$SKIP_LAUNCH" != "1" ]]; then
  if [[ -z "$SIMULATOR_DEVICE_ID" ]]; then
    SIMULATOR_DEVICE_ID="$(pick_simulator_device)"
  fi
  if [[ -z "$SIMULATOR_DEVICE_ID" ]]; then
    echo "No available $DEVICE_NAME simulator found." >&2
    exit 1
  fi
  XCODE_DESTINATION="${GEA_IOS_SIMULATOR_DESTINATION:-}"
  if [[ -z "$XCODE_DESTINATION" && "$GEA_APPLE_UIKIT_PLATFORM" == ios ]]; then
    XCODE_DESTINATION="$(sim_destination_for_udid "$SIMULATOR_DEVICE_ID")"
  fi
  if [[ -z "$XCODE_DESTINATION" ]]; then
    XCODE_DESTINATION="platform=$PLATFORM_NAME Simulator,id=$SIMULATOR_DEVICE_ID"
  fi
fi
EXTRA_BUILD_SETTINGS=()
EXTRA_XCODEBUILD_ARGS=()
# A simulator runs this Mac's architecture natively, but the generic destination
# (gea build) and a Release build compile every simulator architecture: x86_64
# too on Apple Silicon. A package's native library may have one slice (the
# ANGLE of @geastack/native-webgl-angle is arm64), and the link then fails.
# sysctl names the hardware even under Rosetta; uname answers when a sandbox
# denies sysctl, which would otherwise pick x86_64 on Apple Silicon.
if [[ "$DESTINATION" == "simulator" ]]; then
  if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 || "$(uname -m)" == arm64 ]]; then
    EXTRA_BUILD_SETTINGS+=("ARCHS=arm64")
  else
    EXTRA_BUILD_SETTINGS+=("ARCHS=x86_64")
  fi
fi
IOS_DEVICE_ID="${GEA_IOS_DEVICE_ID:-}"
if [[ "$DESTINATION" == "device" ]]; then
  SDK="$DEVICE_SDK"
  XCODE_DESTINATION="${GEA_IOS_DEVICE_DESTINATION:-generic/platform=$PLATFORM_NAME}"
  if [[ -z "$IOS_DEVICE_ID" && "$SKIP_LAUNCH" != "1" ]]; then
    IOS_DEVICE_ID="$(pick_device)"
    if [[ -n "$IOS_DEVICE_ID" ]]; then
      echo "Using $PLATFORM_NAME device $IOS_DEVICE_ID. Override with GEA_IOS_DEVICE_ID." >&2
    fi
  fi
  if [[ -z "$IOS_DEVICE_ID" && "$SKIP_LAUNCH" != "1" ]]; then
    echo "No available $DEVICE_NAME device found for install or launch." >&2
    echo "Pair your $DEVICE_NAME with Xcode, or set GEA_IOS_DEVICE_ID." >&2
    if [[ "$GEA_APPLE_UIKIT_PLATFORM" == ios ]]; then
      echo "Enable Developer Mode on the iPhone before launching." >&2
    fi
    exit 1
  fi
  DEVELOPMENT_TEAM="${GEA_IOS_DEVELOPMENT_TEAM:-}"
  if [[ -z "$DEVELOPMENT_TEAM" && "$SKIP_LAUNCH" != "1" ]]; then
    if DEVELOPMENT_TEAM="$(node "$IOS_DIR/detect-development-team.mjs")"; then
      echo "Using Xcode development team $DEVELOPMENT_TEAM. Override with GEA_IOS_DEVELOPMENT_TEAM." >&2
    else
      DEVELOPMENT_TEAM=""
    fi
  fi
  if [[ -z "$DEVELOPMENT_TEAM" ]]; then
    if [[ "$SKIP_LAUNCH" != "1" ]]; then
      echo "Device builds require GEA_IOS_DEVELOPMENT_TEAM for Xcode automatic signing." >&2
      echo "The script also checks Xcode preferences and installed provisioning profiles, but no unambiguous team was found." >&2
      echo "Example: GEA_IOS_DEVELOPMENT_TEAM=ABCDE12345 gea run --target $GEA_APPLE_UIKIT_PLATFORM --mode device --app $APP_ID" >&2
      exit 1
    fi
    echo "GEA_IOS_DEVELOPMENT_TEAM is not set; building an unsigned $DEVICE_SDK binary." >&2
    echo "Set GEA_IOS_DEVELOPMENT_TEAM to install or launch on your $DEVICE_NAME." >&2
    EXTRA_BUILD_SETTINGS+=("CODE_SIGNING_ALLOWED=NO")
    EXTRA_BUILD_SETTINGS+=("CODE_SIGNING_REQUIRED=NO")
    EXTRA_BUILD_SETTINGS+=("CODE_SIGN_IDENTITY=")
  else
    if [[ "$GEA_APPLE_UIKIT_PLATFORM" == tvos && -n "$IOS_DEVICE_ID" && -z "${GEA_IOS_DEVICE_DESTINATION:-}" ]]; then
      DEVICE_UDID="$(xcrun devicectl device info details --device "$IOS_DEVICE_ID" \
        --quiet --timeout "${GEA_IOS_DEVICECTL_TIMEOUT:-30}" --json-output /dev/stdout | node -e '
          const device = JSON.parse(require("node:fs").readFileSync(0, "utf8")).result;
          if (device.hardwareProperties?.platform !== "tvOS" || device.hardwareProperties.reality === "simulated") {
            throw new Error("Select a physical Apple TV with GEA_IOS_DEVICE_ID.");
          }
          process.stdout.write(device.hardwareProperties.udid);
        ')"
      XCODE_DESTINATION="platform=tvOS,id=$DEVICE_UDID"
    fi
    EXTRA_BUILD_SETTINGS+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
    EXTRA_BUILD_SETTINGS+=("CODE_SIGN_STYLE=Automatic")
    ALLOW_PROVISIONING_UPDATES="${GEA_IOS_ALLOW_PROVISIONING_UPDATES:-}"
    if [[ -z "$ALLOW_PROVISIONING_UPDATES" && "$SKIP_LAUNCH" != "1" ]]; then
      ALLOW_PROVISIONING_UPDATES="1"
    fi
    if [[ "$ALLOW_PROVISIONING_UPDATES" == "1" ]]; then
      echo "Allowing Xcode to create or update $PLATFORM_NAME provisioning profiles." >&2
      echo "Set GEA_IOS_ALLOW_PROVISIONING_UPDATES=0 to disable this." >&2
      EXTRA_XCODEBUILD_ARGS+=("-allowProvisioningUpdates")
      if [[ "$GEA_APPLE_UIKIT_PLATFORM" == tvos && "$XCODE_DESTINATION" != generic/* ]]; then
        EXTRA_XCODEBUILD_ARGS+=("-allowProvisioningDeviceRegistration")
      fi
    fi
  fi
fi

# xcodebuild's destination resolution is intermittently empty when a connected
# real iPhone lacks its device-support platform — even an explicit simulator
# destination then fails to match. Retry on that specific flake (re-settling the
# sim first); any other failure breaks out immediately.
XCODEBUILD_LOG="$(mktemp "${TMPDIR:-/tmp}/gea-ios-xcodebuild.XXXXXX")"
XCODEBUILD_ATTEMPTS="${GEA_IOS_BUILD_ATTEMPTS:-3}"
xcodebuild_status=1
for ((xcodebuild_attempt = 1; xcodebuild_attempt <= XCODEBUILD_ATTEMPTS; xcodebuild_attempt++)); do
  set +e
  xcodebuild \
    ${EXTRA_XCODEBUILD_ARGS[@]+"${EXTRA_XCODEBUILD_ARGS[@]}"} \
    -project "$PROJECT_PATH" \
    -scheme GeaIos \
    -configuration "$CONFIGURATION" \
    -sdk "$SDK" \
    -destination "$XCODE_DESTINATION" \
    -derivedDataPath "$DERIVED_DATA" \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
    ${EXTRA_BUILD_SETTINGS[@]+"${EXTRA_BUILD_SETTINGS[@]}"} \
    build 2>&1 | tee "$XCODEBUILD_LOG"
  xcodebuild_status=${PIPESTATUS[0]}
  set -e
  [[ $xcodebuild_status -eq 0 ]] && break
  if [[ "$DESTINATION" == "simulator" ]] && grep -q "Unable to find a destination" "$XCODEBUILD_LOG"; then
    echo "xcodebuild could not resolve the simulator destination (flaky with a connected device); re-settling sim and retrying ($xcodebuild_attempt/$XCODEBUILD_ATTEMPTS)." >&2
    if [[ -n "$SIMULATOR_DEVICE_ID" ]]; then
      xcrun simctl boot "$SIMULATOR_DEVICE_ID" >/dev/null 2>&1 || true
      xcrun simctl bootstatus "$SIMULATOR_DEVICE_ID" -b >/dev/null 2>&1 || true
    fi
    continue
  fi
  break
done
rm -f "$XCODEBUILD_LOG"
[[ $xcodebuild_status -eq 0 ]] || exit "$xcodebuild_status"

APP_PRODUCT="$DERIVED_DATA/Build/Products/$CONFIGURATION-$SDK/$APP_NAME.app"
echo "Built $APP_PRODUCT"

if [[ "$DESTINATION" == "simulator" && "$SKIP_LAUNCH" != "1" ]]; then
  if [[ -z "$SIMULATOR_DEVICE_ID" ]]; then
    SIMULATOR_DEVICE_ID="$(pick_simulator_device)"
  fi
  if [[ -z "$SIMULATOR_DEVICE_ID" ]]; then
    echo "No available $DEVICE_NAME simulator found; build succeeded without launch." >&2
    exit 0
  fi
  show_simulator_device "$SIMULATOR_DEVICE_ID"
  xcrun simctl boot "$SIMULATOR_DEVICE_ID" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$SIMULATOR_DEVICE_ID" -b >/dev/null || true
  xcrun simctl install "$SIMULATOR_DEVICE_ID" "$APP_PRODUCT"
  xcrun simctl launch "$SIMULATOR_DEVICE_ID" "$BUNDLE_ID"
fi

if [[ "$DESTINATION" == "device" && "$SKIP_LAUNCH" != "1" ]]; then
  if [[ -z "$IOS_DEVICE_ID" ]]; then
    IOS_DEVICE_ID="$(pick_device)"
  fi
  if [[ -z "$IOS_DEVICE_ID" ]]; then
    echo "No available $DEVICE_NAME device found; build succeeded without launch." >&2
    exit 0
  fi
  xcrun devicectl --timeout "${GEA_IOS_DEVICECTL_TIMEOUT:-60}" device install app --device "$IOS_DEVICE_ID" "$APP_PRODUCT"
  xcrun devicectl --timeout "${GEA_IOS_DEVICECTL_TIMEOUT:-60}" device process launch --terminate-existing --activate --device "$IOS_DEVICE_ID" "$BUNDLE_ID"
fi
