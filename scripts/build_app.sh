#!/bin/zsh
# Builds dist/Reverie.app. Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
BIN=$(swift build -c release --show-bin-path)
APP=dist/Reverie.app
# Assemble next to the old app and swap at the end, so a failed build never leaves a broken one.
NEW=$(mktemp -d "${TMPDIR:-/tmp}/reverie-build.XXXXXX")
trap 'rm -rf "$NEW"' EXIT
C="$NEW/Reverie.app/Contents"
mkdir -p "$C/MacOS" "$C/Resources" dist
cp "$BIN/Reverie" "$C/MacOS/Reverie"
cp "$BIN/reverie-cli" "$C/MacOS/reverie-cli"
if [[ ! -f dist/AppIcon.icns || scripts/icon.swift -nt dist/AppIcon.icns ]]; then
  swift scripts/icon.swift "$NEW/AppIcon.iconset"
  iconutil -c icns "$NEW/AppIcon.iconset" -o dist/AppIcon.icns
fi
cp dist/AppIcon.icns "$C/Resources/AppIcon.icns"
cat > "$C/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.reverie.editor</string>
  <key>CFBundleName</key><string>Reverie</string>
  <key>CFBundleDisplayName</key><string>Reverie</string>
  <key>CFBundleExecutable</key><string>Reverie</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Reverie records your voice when you add a voiceover.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Reverie transcribes speech in your videos on this Mac.</string>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>app.reverie.project</string>
    <key>UTTypeDescription</key><string>Reverie Project</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>reverie</string></array></dict>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array>
    <dict><key>CFBundleTypeName</key><string>Reverie Project</string><key>CFBundleTypeRole</key><string>Editor</string><key>LSHandlerRank</key><string>Owner</string><key>LSItemContentTypes</key><array><string>app.reverie.project</string></array></dict>
    <dict><key>CFBundleTypeName</key><string>Media</string><key>CFBundleTypeRole</key><string>Viewer</string><key>LSHandlerRank</key><string>Alternate</string><key>LSItemContentTypes</key><array><string>public.movie</string><string>public.audio</string><string>public.image</string></array></dict>
  </array>
</dict></plist>
PLIST
codesign --force --deep --sign - "$NEW/Reverie.app" 2>/dev/null
rm -rf "$APP"
mv "$NEW/Reverie.app" "$APP"
echo "Built $APP"
