#!/bin/bash
# 编译并打包安装镜像: build/DevelopFilm-<版本>.dmg
#   SIGN_IDENTITY="Developer ID Application: …" scripts/dmg.sh   用开发者证书签名 (之后仍需公证)
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build.sh
APP=build/DevelopFilm.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG=build/DevelopFilm-$VERSION.dmg
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/DevelopFilm.app"
ln -s /Applications "$STAGE/Applications"
echo "▸ 安装镜像"
hdiutil create -quiet -volname "DevelopFilm $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG"
[[ -z "${SIGN_IDENTITY:-}" ]] || codesign --sign "$SIGN_IDENTITY" "$DMG"
hdiutil verify -quiet "$DMG"
echo "✓ $DMG"
