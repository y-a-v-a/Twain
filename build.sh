#!/bin/bash
set -euo pipefail

RELEASE=0
RUN=0

for arg in "$@"; do
    case "$arg" in
        --release) RELEASE=1 ;;
        --run)     RUN=1 ;;
        --clean)
            echo "Cleaning build artifacts..."
            swift package clean
            rm -rf .build/debug/Twain.app .build/release/Twain.app
            echo "Clean."
            exit 0
            ;;
        *) echo "Usage: $0 [--release] [--run] [--clean]"; exit 1 ;;
    esac
done

if [ $RELEASE -eq 1 ]; then
    CONFIG="release"
    echo "Building Twain (release)..."
    swift build -c release
else
    CONFIG="debug"
    echo "Building Twain (debug)..."
    swift build
fi

BUILD_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP_BUNDLE=".build/$CONFIG/Twain.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
# Remove before copying: overwriting the executable in place reuses its inode, and once
# the old binary has been launched, the kernel's cached signature for that inode kills
# the next launch with "Taskgated Invalid Signature" (launchd spawn error 162).
rm -f "$APP_BUNDLE/Contents/MacOS/Twain"
cp ".build/$CONFIG/Twain" "$APP_BUNDLE/Contents/MacOS/Twain"
cp packaging/Info.plist "$APP_BUNDLE/Contents/Info.plist"
cp packaging/Twain.icns "$APP_BUNDLE/Contents/Resources/Twain.icns"
cp packaging/Twain.sdef "$APP_BUNDLE/Contents/Resources/Twain.sdef"
# The `twain` CLI ships in the bundle so the app's "Install Command Line Tool…"
# menu item can copy it to ~/.bin without a source checkout.
install -m 755 cli/twain "$APP_BUNDLE/Contents/Resources/twain"
# Licence notices for the bundled Mermaid libraries (MIT and EPL-2.0); EPL requires telling
# recipients of object code where its source is, so the notices ship with the app.
cp THIRD-PARTY-NOTICES.md "$APP_BUNDLE/Contents/Resources/THIRD-PARTY-NOTICES.md"
# Copy the Textual resource bundle (Prism.js syntax highlighting) and the SwiftUIMath bundle
# (math fonts for Textual's `.math` extension, which Twain enables — see MarkdownSyntax.swift).
# Without the fonts, formulas draw blank.
rm -rf "$APP_BUNDLE/Contents/Resources/"*.bundle
cp -r "$BUILD_DIR/textual_Textual.bundle" "$APP_BUNDLE/Contents/Resources/"
cp -r "$BUILD_DIR/swiftui-math_SwiftUIMath.bundle" "$APP_BUNDLE/Contents/Resources/"

# Quick Look preview extension: hand-assembled appex (SPM can't build .appex
# targets). The binary's entry point is NSExtensionMain, set at link time in
# Package.swift. Signed before the outer app, sandboxed via entitlements —
# unsandboxed app extensions are not loaded.
APPEX="$APP_BUNDLE/Contents/PlugIns/TwainQuickLook.appex"
rm -rf "$APPEX"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "$BUILD_DIR/TwainQuickLook" "$APPEX/Contents/MacOS/TwainQuickLook"
cp packaging/quicklook/Info.plist "$APPEX/Contents/Info.plist"
# The appex is its own main bundle, so it needs its own copies of both resource
# bundles (Prism.js for code highlighting, math fonts for formulas).
cp -r "$BUILD_DIR/textual_Textual.bundle" "$APPEX/Contents/Resources/"
cp -r "$BUILD_DIR/swiftui-math_SwiftUIMath.bundle" "$APPEX/Contents/Resources/"

# Release binaries ship without local symbols (~3MB of symbol/string tables across the two
# executables). External symbols and Swift metadata survive, so extension loading and the
# AppleScript dictionary are unaffected; debug builds stay unstripped for usable backtraces.
if [ $RELEASE -eq 1 ]; then
    strip -x "$APP_BUNDLE/Contents/MacOS/Twain"
    strip -x "$APPEX/Contents/MacOS/TwainQuickLook"
fi

# SIGN_IDENTITY selects the signature: unset/"-" is ad-hoc (local and CI builds), a
# "Developer ID Application: …" identity produces a distributable build. Distribution
# signing adds the hardened runtime and a secure timestamp, both required for
# notarization, and fails loudly instead of falling back.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [ "$SIGN_IDENTITY" = "-" ]; then
    sign() { codesign --force --sign - "$@" 2>/dev/null || true; }
else
    sign() { codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp "$@"; }
fi

sign --entitlements packaging/quicklook/TwainQuickLook.entitlements "$APPEX"

# Re-sign the assembled bundle so the fresh binary and resources carry a consistent
# signature. Must come after the appex is signed: adding PlugIns content invalidates
# the outer seal.
sign "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"

if [ $RUN -eq 1 ]; then
    echo "Opening Twain..."
    open -a "$(pwd)/$APP_BUNDLE" docs/test.md
fi
