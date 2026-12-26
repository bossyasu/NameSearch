#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="NameSearch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/ja.lproj"
cp ".build/release/NameSearch" "$APP/Contents/MacOS/NameSearch"

# Build AppIcon.icns from icon.png (1024x1024) if present
if [ -f icon.png ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for size in 16 32 128 256 512; do
        sips -z $size $size icon.png --out "$ICONSET/icon_${size}x${size}.png" > /dev/null
        sips -z $((size * 2)) $((size * 2)) icon.png --out "$ICONSET/icon_${size}x${size}@2x.png" > /dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>NameSearch</string>
    <key>CFBundleDisplayName</key>
    <string>NameSearch</string>
    <key>CFBundleIdentifier</key>
    <string>local.uch.namesearch</string>
    <key>CFBundleExecutable</key>
    <string>NameSearch</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleShortVersionString</key>
    <string>0.6</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>ja</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSDesktopFolderUsageDescription</key>
    <string>ファイル名検索のためにデスクトップを走査します。</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>ファイル名検索のために書類フォルダを走査します。</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>ファイル名検索のためにダウンロードフォルダを走査します。</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>ファイル名検索のためにネットワークボリュームを走査します。</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>ファイル名検索のためにリムーバブルボリュームを走査します。</string>
</dict>
</plist>
PLIST

# Sign with a stable self-signed identity if present, so macOS keeps
# folder-access grants across rebuilds. Ad-hoc signing changes the
# code identity every build and TCC asks again each time.
IDENTITY="NameSearch Signing"
if security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
    codesign --force --deep --sign "$IDENTITY" "$APP"
    echo "Signed with: $IDENTITY"
else
    codesign --force --deep --sign - "$APP"
    echo "Ad-hoc signed. Create a code-signing certificate named"
    echo "'$IDENTITY' in Keychain Access to keep folder-access grants."
fi
echo "Built: $(pwd)/$APP"
echo "Install: cp -R $APP /Applications/"
