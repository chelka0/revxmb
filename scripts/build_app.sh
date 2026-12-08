#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# Build standalone native macOS application bundle: dist/OSXMB.app
# Works on macOS Ventura (13.0)+ / Sonoma / Sequoia (Apple Silicon & Intel)
# Requires FULL Xcode (App Store or developer.apple.com), not just Command Line Tools: the SwiftUI
# macros used by the configurator UI (@State and friends) do not expand without the SwiftUIMacros
# plugin, which ships only inside Xcode ("xcode-select -p" must end in Xcode*.app/Contents/Developer).
# ============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

# 0. Fail early on a Command Line Tools toolchain: `swift build` would die deep inside SwiftUI with
# "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found", which reads like
# broken code but is only the missing Xcode macro plugin. DEVELOPER_DIR overrides xcode-select.
TOOLCHAIN_PATH="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
if [[ "$TOOLCHAIN_PATH" != *Xcode*.app/Contents/Developer* ]]; then
    echo "Error: the active toolchain is '${TOOLCHAIN_PATH:-none}' — Command Line Tools alone cannot" >&2
    echo "expand the SwiftUI macros this app uses. Full Xcode is required." >&2
    if ls -d /Applications/Xcode*.app >/dev/null 2>&1; then
        echo "Xcode is installed but not selected. Run:" >&2
        echo "  sudo xcode-select -s $(ls -d /Applications/Xcode*.app | head -1)/Contents/Developer" >&2
    else
        echo "Install Xcode (App Store), then:" >&2
        echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
    fi
    echo "(Non-standard Xcode location: prefix this script with DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer.)" >&2
    exit 1
fi

APP_NAME="OSXMB"
BUNDLE_ID="io.github.chelka0.osx-xmb"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

# 1. Re-extract resources from ps3_xmb_res.7z.* if missing
if [[ ! -f "$ROOT_DIR/Sources/OSXMB/Resources/presets.json" ]]; then
    echo "==> Extracting PS3 XMB resources from split archive..."
    python3 "$ROOT_DIR/scripts/extract_xmb_resources.py"
fi

# 2. Build Release executable via Swift Package Manager
if [[ "${1:-}" == "--universal" ]]; then
    echo "==> Compiling Swift + Metal Universal2 binary (arm64 + x86_64, Release)..."
    swift build -c release --arch arm64 --arch x86_64
    BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/${APP_NAME}"
else
    echo "==> Compiling Swift + Metal native binary (Release)..."
    swift build -c release
    BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
fi

if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

# 3. Assemble .app bundle structure
echo "==> Packaging ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# Copy PS3 resources & Metal shader source
cp -R "$ROOT_DIR/Sources/OSXMB/Resources" "$RESOURCES_DIR/Resources"
cp "$ROOT_DIR/Sources/OSXMB/Shaders/XMBShaders.msl" "$RESOURCES_DIR/XMBShaders.msl"

# Optional: precompile Metal shader library into default.metallib if Metal toolchain is installed.
# Set OSXMB_STRICT_METAL=1 (CI does) to turn a shader compile error into a hard build failure instead of
# silently falling back to runtime compilation of a broken XMBShaders.msl.
STRICT_METAL="${OSXMB_STRICT_METAL:-0}"
if xcrun -sdk macosx metal -v >/dev/null 2>&1; then
    echo "==> Precompiling XMBShaders.msl -> default.metallib..."
    TMP_AIR="$(mktemp -t xmb_shaders).air"
    if xcrun -sdk macosx metal -x metal -c "$ROOT_DIR/Sources/OSXMB/Shaders/XMBShaders.msl" -o "$TMP_AIR" && \
       xcrun -sdk macosx metallib "$TMP_AIR" -o "$RESOURCES_DIR/default.metallib"; then
        echo "    Precompiled default.metallib successfully."
        if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
            echo "::notice title=Metal shaders::XMBShaders.msl compiled with the Metal toolchain -> default.metallib"
        fi
    else
        rm -f "$TMP_AIR"
        if [[ "$STRICT_METAL" == "1" ]]; then
            echo "ERROR: XMBShaders.msl failed to compile with the Metal toolchain (OSXMB_STRICT_METAL=1)." >&2
            exit 1
        fi
        echo "    Metal precompilation skipped (will compile XMBShaders.msl at runtime)."
    fi
    rm -f "$TMP_AIR"
else
    echo "==> Metal CLI toolchain not present; XMBShaders.msl will compile at runtime via MTLDevice.makeLibrary(source:)."
fi

# 4. Write Info.plist (LSUIElement = true so it runs cleanly in Menu Bar without Dock clutter)
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ru</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>OSXMB Waves</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.12.0</string>
    <key>CFBundleVersion</key>
    <string>14</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>OSXMB Config</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Owner</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>${BUNDLE_ID}.config</string>
            </array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>${BUNDLE_ID}.config</string>
            <key>UTTypeDescription</key>
            <string>OSXMB Config</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.json</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>osxmb</string>
                </array>
            </dict>
        </dict>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# 5. Ad-hoc codesign so macOS Gatekeeper / SMAppService accepts local execution
if command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo ""
echo "Success! Built macOS wallpaper app:"
echo "  $APP_BUNDLE"
echo ""
echo "Launch with:"
echo "  open \"$APP_BUNDLE\""
echo "Or copy to /Applications:"
echo "  cp -R \"$APP_BUNDLE\" /Applications/"
