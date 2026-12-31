#!/bin/bash
# Build Recon Studio (.app bundle) + recon CLI.
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=${1:-release}
APP=build/ReconStudio.app

swift build -c "$CONFIG" --product ReconStudio
swift build -c "$CONFIG" --product recon

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/ReconStudio" "$APP/Contents/MacOS/ReconStudio"
cp ".build/$CONFIG/recon" "build/recon"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>              <string>ReconStudio</string>
    <key>CFBundleIdentifier</key>             <string>com.steve.recon-studio</string>
    <key>CFBundleName</key>                   <string>Recon Studio</string>
    <key>CFBundleDisplayName</key>            <string>Recon Studio</string>
    <key>CFBundleShortVersionString</key>     <string>1.0</string>
    <key>CFBundleVersion</key>                <string>1</string>
    <key>CFBundlePackageType</key>            <string>APPL</string>
    <key>LSMinimumSystemVersion</key>         <string>15.0</string>
    <key>NSHighResolutionCapable</key>        <true/>
    <key>NSPrincipalClass</key>               <string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>ZIP archive</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSItemContentTypes</key><array><string>public.zip-archive</string></array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>Folder of images</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSItemContentTypes</key><array><string>public.folder</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" 2>/dev/null || true
echo "Built: $APP  and  build/recon"
