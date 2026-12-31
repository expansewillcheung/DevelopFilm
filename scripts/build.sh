#!/bin/bash
# 构建 DevelopFilm.app
#   scripts/build.sh            发布版, 产物在 build/DevelopFilm.app
#   scripts/build.sh --run      构建后启动
#   scripts/build.sh --test     构建后运行自检 (GPU 与 CPU 参考实现对照 + 性能数据)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
APP=$ROOT/build/DevelopFilm.app
export MACOSX_DEPLOYMENT_TARGET=27.0

fail() { echo "错误: $*" >&2; exit 1; }
[[ $(uname -m) == arm64 ]] || fail "需要 Apple 芯片的 Mac"
command -v cargo >/dev/null || fail "未安装 Rust。运行: curl https://sh.rustup.rs -sSf | sh"
SDK=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || fail "找不到 macOS SDK。运行: sudo xcode-select -s /Applications/Xcode.app"
[[ ${SDK%%.*} -ge 27 ]] || fail "需要 macOS 27 SDK (Xcode 27), 当前是 $SDK"
xcrun metal --version >/dev/null 2>&1 || fail "缺少 Metal 工具链。运行: xcodebuild -downloadComponent MetalToolchain"

echo "▸ Rust 核心"
(cd core && cargo build --release --lib)

echo "▸ Metal 着色器"
mkdir -p build/shaders
AIR=()
for f in app/Sources/DevelopFilm/Shaders/*.metal; do
    o=build/shaders/$(basename "$f" .metal).air
    xcrun -sdk macosx metal -std=metal4.0 -O2 -ffast-math -Wall -mmacosx-version-min=27.0 \
        -I app/Sources/CDFCore/include -c "$f" -o "$o" && AIR+=("$o") || BAD="${BAD:-} $(basename "$f")"
done
[[ -n "${BAD:-}" ]] || xcrun -sdk macosx metallib "${AIR[@]}" -o build/shaders/default.metallib

echo "▸ Swift"
# libdfcore.a 改动后 SwiftPM 不会自动重新链接
rm -f app/.build/release/DevelopFilm
swift build --package-path app -c release
[[ -z "${BAD:-}" ]] || fail "着色器编译失败:$BAD"
BIN=$(swift build --package-path app -c release --show-bin-path)/DevelopFilm

echo "▸ 打包"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
cp build/shaders/default.metallib "$APP/Contents/Resources/"
cp LICENSE NOTICE.md core/data/SPEKTRAFILM_LICENSE.txt core/data/CHANGELOG.txt "$APP/Contents/Resources/"
cp app/Info.plist "$APP/Contents/"
ICON=build/AppIcon.iconset
mkdir -p "$ICON"
for n in 16 32 128 256 512; do
    sips -z $n $n app/Resources/AppIcon.png --out "$ICON/icon_${n}x${n}.png" >/dev/null
    sips -z $((n * 2)) $((n * 2)) app/Resources/AppIcon.png --out "$ICON/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$ICON" -o "$APP/Contents/Resources/AppIcon.icns"
# 本机使用的临时签名; 对外分发请换成 Developer ID 并公证
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$APP"
echo "✓ $APP"

case "${1:-}" in
    --run) open "$APP" ;;
    --test) "$APP/Contents/MacOS/DevelopFilm" --self-test ;;
esac
