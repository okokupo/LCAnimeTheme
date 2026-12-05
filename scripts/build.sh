#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build dist logs

VERSION="$(tr -d '[:space:]' < VERSION)"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo 'dev')"
OUTPUT="$PROJECT_DIR/build/LCAnimeTheme.dylib"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "ERROR: Full Xcode not found at $DEVELOPER_DIR"
  exit 2
fi

echo "=== Toolchain ==="
xcodebuild -version
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "iPhoneOS SDK: $SDK_PATH"

echo "=== Running host-side unit tests ==="
bash "$PROJECT_DIR/scripts/run_host_tests.sh"

echo "=== Compiling LCAnimeTheme.dylib (arm64-apple-ios15.0) ==="
set -x
xcrun --sdk iphoneos clang \
  -target arm64-apple-ios15.0 \
  -isysroot "$SDK_PATH" \
  -dynamiclib \
  -fobjc-arc \
  -fblocks \
  -O2 -g \
  -Wall -Wextra \
  -Wno-unused-parameter \
  -Wno-deprecated-declarations \
  -DLCAT_BUILD_COMMIT="@\"${COMMIT}\"" \
  -framework Foundation \
  -framework UIKit \
  -framework QuartzCore \
  -framework CoreGraphics \
  -framework CoreText \
  -framework ImageIO \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreMotion \
  -framework PhotosUI \
  -framework UniformTypeIdentifiers \
  -framework LocalAuthentication \
  -framework WebKit \
  -framework GameController \
  -lz \
  -install_name @rpath/LCAnimeTheme.dylib \
  Sources/LCATCommon.m \
  Sources/LCATZipArchive.m \
  Sources/LCATHostBridge.m \
  Sources/LCATThemeModel.m \
  Sources/LCATGlassAndDecor.m \
  Sources/LCATBackgroundEngine.m \
  Sources/LCATAudioAndMascot.m \
  Sources/LCATThemePackManager.m \
  Sources/LCATAppCells.m \
  Sources/LCATSpringBoardUI.m \
  Sources/LCATGameDetailEditor.m \
  Sources/LCATGameDetailSheet.m \
  Sources/LCATJITManagerViewController.m \
  Sources/LCATUnusedContainerPickerViewController.m \
  Sources/LCATGameControllerNavigator.m \
  Sources/LCATSettingsViewController.m \
  Sources/LCATPageBeautifier.m \
  Sources/LCATLauncherViewController.m \
  Sources/LCATEntry.m \
  -o "$OUTPUT"
set +x

echo "=== Code signing & Mach-O verification ==="
codesign --force --sign "${LCAT_SIGN_IDENTITY:--}" --timestamp=none "$OUTPUT"
codesign --verify --strict --verbose=2 "$OUTPUT"
file "$OUTPUT"
xcrun lipo -archs "$OUTPUT"
xcrun otool -L "$OUTPUT"
python3 scripts/verify_macho.py "$OUTPUT"

cp "$OUTPUT" "$PROJECT_DIR/dist/LCAnimeTheme.dylib"

echo "=== Packaging KanameRana_Default.lctheme ==="
python3 scripts/pack_default_theme.py "$PROJECT_DIR/assets/KanameRana_Default" "$PROJECT_DIR/dist/KanameRana_Default.lctheme"

echo "=== Validating KanameRana_Default.lctheme via native ZIP verifier ==="
"$PROJECT_DIR/build/lcat_host_tests" "$PROJECT_DIR/dist/KanameRana_Default.lctheme"

echo "=== Checksums ==="
(cd "$PROJECT_DIR/dist" && shasum -a 256 LCAnimeTheme.dylib KanameRana_Default.lctheme | tee SHA256SUMS.txt)
echo "BUILD VERIFIED SUCCESSFULLY -> dist/LCAnimeTheme.dylib & dist/KanameRana_Default.lctheme"
