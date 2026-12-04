#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IDENTITY_SOURCE="$ROOT/Sources/FanCtlHelperXPC/HelperProtocol.swift"

read_swift_constant() {
    local name="$1"
    local value
    value="$(sed -n "s/^[[:space:]]*public static let $name = \"\\(.*\\)\"[[:space:]]*$/\\1/p" "$IDENTITY_SOURCE" | sed -n '1p')"
    if [[ -z "$value" ]]; then
        echo "Could not read Swift constant: $name" >&2
        exit 1
    fi
    printf '%s\n' "$value"
}

APP_NAME="$(read_swift_constant appName)"
APP_EXECUTABLE="$(read_swift_constant appExecutableName)"
BUNDLE_ID="$(read_swift_constant appBundleIdentifier)"
HELPER_BUNDLE_ID="$(read_swift_constant helperBundleIdentifier)"
HELPER_ID="$HELPER_BUNDLE_ID"
HELPER_EXECUTABLE="$(read_swift_constant helperExecutableName)"

APP="$ROOT/.build/$APP_NAME.app"
BUILD_CONFIGURATION="${BUILD_CONFIGURATION:-debug}"
PACKAGING_MODE="${PACKAGING_MODE:-development}"
IS_DISTRIBUTION_BUILD=false
BIN="$ROOT/.build/$BUILD_CONFIGURATION/mfc"
HELPER_BIN="$ROOT/.build/$BUILD_CONFIGURATION/mfc-helper"
APP_VERSION="${APP_VERSION:-0.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-0}"
export BUILD_NUMBER
GENERATED_ASSETS="$ROOT/.build/packaging-assets"
GENERATED_ICON="$GENERATED_ASSETS/AppIcon.icns"
DSYM_OUTPUT_DIR="$ROOT/.build/dSYMs/$APP_VERSION-$BUILD_NUMBER"

case "$BUILD_CONFIGURATION" in
    debug|release) ;;
    *)
        echo "Unsupported BUILD_CONFIGURATION: $BUILD_CONFIGURATION (expected debug or release)" >&2
        exit 2
        ;;
esac

case "$PACKAGING_MODE" in
    development|release) ;;
    *)
        echo "Unsupported PACKAGING_MODE: $PACKAGING_MODE (expected development or release)" >&2
        exit 2
        ;;
esac

if [[ ! "$APP_VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "Invalid APP_VERSION: $APP_VERSION" >&2
    exit 2
fi

if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Invalid BUILD_NUMBER: $BUILD_NUMBER" >&2
    exit 2
fi

if [[ "$PACKAGING_MODE" == "release" ]]; then
    IS_DISTRIBUTION_BUILD=true
    if [[ "$BUILD_CONFIGURATION" != "release" ]]; then
        echo "Release packaging requires BUILD_CONFIGURATION=release." >&2
        exit 2
    fi
    if [[ "$BUILD_NUMBER" == "0" ]]; then
        echo "Release packaging requires a numeric release version and a positive build number." >&2
        exit 2
    fi
else
    cat >&2 <<EOF
Creating an unsigned development bundle.
This output supports UI/sensor testing only; privileged fan control requires a signed build.
Use scripts/package-release.sh for distribution.
EOF
fi

for required_file in \
    "$ROOT/Resources/AppIcon.png" \
    "$ROOT/LICENSE"; do
    if [[ ! -f "$required_file" ]]; then
        echo "Required packaging input is missing: $required_file" >&2
        exit 1
    fi
done

cd "$ROOT"
"$ROOT/scripts/generate-app-icon.sh" "$GENERATED_ASSETS" >/dev/null
if [[ ! -f "$GENERATED_ICON" ]]; then
    echo "App icon generation did not produce: $GENERATED_ICON" >&2
    exit 1
fi

MACOS_MIN_VERSION="27.0"
MACOS_SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
swift build -c "$BUILD_CONFIGURATION" --product mfc --sdk "$MACOS_SDK_PATH" \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -Xlinker -platform_version -Xlinker macos -Xlinker "$MACOS_MIN_VERSION" -Xlinker "$MACOS_SDK_VERSION"
swift build -c "$BUILD_CONFIGURATION" --product mfc-helper --sdk "$MACOS_SDK_PATH"

for executable in "$BIN" "$HELPER_BIN"; do
    if [[ ! -f "$executable" || ! -x "$executable" ]]; then
        echo "Expected executable was not produced: $executable" >&2
        exit 1
    fi
done

if [[ "$PACKAGING_MODE" == "release" ]]; then
    for command_name in dsymutil strip; do
        if ! xcrun --find "$command_name" >/dev/null 2>&1; then
            echo "Required release tool is unavailable: $command_name" >&2
            exit 1
        fi
    done

    rm -rf "$DSYM_OUTPUT_DIR"
    mkdir -p "$DSYM_OUTPUT_DIR"
    xcrun dsymutil "$BIN" -o "$DSYM_OUTPUT_DIR/$APP_EXECUTABLE.dSYM"
    xcrun dsymutil "$HELPER_BIN" -o "$DSYM_OUTPUT_DIR/$HELPER_EXECUTABLE.dSYM"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Library/LaunchServices"
mkdir -p "$APP/Contents/Resources"
mkdir -p "$APP/Contents/Frameworks"
ditto "$ROOT/.build/$BUILD_CONFIGURATION/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$BIN" "$APP/Contents/MacOS/$APP_EXECUTABLE"
chmod +x "$APP/Contents/MacOS/$APP_EXECUTABLE"
APP_LINKED_SDK="$(xcrun vtool -show-build "$APP/Contents/MacOS/$APP_EXECUTABLE" | awk '$1 == "sdk" { print $2; exit }')"
if [[ "$APP_LINKED_SDK" != "$MACOS_SDK_VERSION" ]]; then
    echo "App linked SDK '$APP_LINKED_SDK' does not match build SDK '$MACOS_SDK_VERSION'." >&2
    exit 1
fi
cp "$HELPER_BIN" "$APP/Contents/Library/LaunchServices/$HELPER_EXECUTABLE"
chmod +x "$APP/Contents/Library/LaunchServices/$HELPER_EXECUTABLE"
cp "$GENERATED_ICON" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/.build/artifacts/sparkle/Sparkle/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"

if [[ "$PACKAGING_MODE" == "release" ]]; then
    xcrun strip -Sx "$APP/Contents/MacOS/$APP_EXECUTABLE"
    xcrun strip -Sx "$APP/Contents/Library/LaunchServices/$HELPER_EXECUTABLE"
fi

/usr/libexec/PlistBuddy -c "Clear dict" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $APP_EXECUTABLE" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $BUNDLE_ID" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleName string $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUMBER" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $APP_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :FanControlDistributionBuild bool $IS_DISTRIBUTION_BUILD" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SMPrivilegedExecutables dict" "$APP/Contents/Info.plist"
python3 - "$APP/Contents/Info.plist" "$HELPER_ID" <<'PY'
import plistlib
import sys
from pathlib import Path
path = Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
info.update({
    "SUFeedURL": "https://jinnyday0719.github.io/menubar-fancontrol/appcast.xml",
    "SUPublicEDKey": "tJOXiC9Nenq3U7vK2pqcSW8qv1jc6rdxwDAra3IVQb8=",
    "SUEnableAutomaticChecks": True,
    "SUScheduledCheckInterval": 86400,
    "SUAllowsAutomaticUpdates": False,
    "SUAutomaticallyUpdate": False,
    "SUEnableSystemProfiling": False,
})
info["SMPrivilegedExecutables"][sys.argv[2]] = f'identifier "{sys.argv[2]}" and certificate leaf[subject.OU] = "93BTXAM95W"'
path.write_bytes(plistlib.dumps(info))
PY
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MACOS_MIN_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$APP/Contents/Info.plist"

require_plist_value() {
    local plist="$1"
    local key="$2"
    local expected="$3"
    local actual
    actual="$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null || true)"
    if [[ "$actual" != "$expected" ]]; then
        echo "Invalid plist value in $plist: $key is '$actual', expected '$expected'" >&2
        exit 1
    fi
}

APP_PLIST="$APP/Contents/Info.plist"

plutil -lint "$APP_PLIST" >/dev/null
require_plist_value "$APP_PLIST" CFBundleExecutable "$APP_EXECUTABLE"
require_plist_value "$APP_PLIST" CFBundleIdentifier "$BUNDLE_ID"
require_plist_value "$APP_PLIST" CFBundleVersion "$BUILD_NUMBER"
require_plist_value "$APP_PLIST" CFBundleShortVersionString "$APP_VERSION"
require_plist_value "$APP_PLIST" LSMinimumSystemVersion "$MACOS_MIN_VERSION"
require_plist_value "$APP_PLIST" CFBundlePackageType APPL
require_plist_value "$APP_PLIST" FanControlDistributionBuild "$IS_DISTRIBUTION_BUILD"
python3 "$ROOT/scripts/verify-smjobbless.py" "$APP" "$HELPER_ID"
APP_ARCHS="$(lipo -archs "$APP/Contents/MacOS/$APP_EXECUTABLE")"
HELPER_ARCHS="$(lipo -archs "$APP/Contents/Library/LaunchServices/$HELPER_EXECUTABLE")"
if [[ "$APP_ARCHS" != "$HELPER_ARCHS" ]]; then
    echo "Executable architecture mismatch: app='$APP_ARCHS', helper='$HELPER_ARCHS'" >&2
    exit 1
fi
if [[ "$PACKAGING_MODE" == "release" && "$APP_ARCHS" != "arm64" ]]; then
    echo "Release artifacts must be arm64-only for the supported Apple Silicon target; found '$APP_ARCHS'." >&2
    exit 1
fi

echo "$APP"
