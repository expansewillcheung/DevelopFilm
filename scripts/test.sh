#!/bin/bash
# 单元测试, 全部在临时图库与临时个人文件夹里进行, 不碰真实图库和照片
#   scripts/test.sh                      Rust 与 Swift 全部测试
#   scripts/test.sh --filter AlbumTests  只跑 Swift 里名字匹配的用例, 其余参数原样交给 swift test
# 照片用 scripts/fetch-testdata.sh 下载; 没有时相关用例跳过。
set -euo pipefail
cd "$(dirname "$0")/.."
command -v cargo >/dev/null || export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=27.0

(cd core && cargo build --release --lib --locked --offline)
[[ $# -gt 0 ]] || (cd core && cargo test --release --locked --offline)

mkdir -p build/shaders
newest=$(ls -t app/Sources/DevelopFilm/Shaders/*.metal app/Sources/CDFCore/include/*.h | head -1)
if [[ ! build/shaders/default.metallib -nt $newest ]]; then
    AIR=()
    for f in app/Sources/DevelopFilm/Shaders/*.metal; do
        o=build/shaders/$(basename "$f" .metal).air
        xcrun -sdk macosx metal -std=metal4.0 -O2 -ffast-math -Wall -mmacosx-version-min=27.0 -I app/Sources/CDFCore/include -c "$f" -o "$o"
        AIR+=("$o")
    done
    xcrun -sdk macosx metallib "${AIR[@]}" -o build/shaders/default.metallib
fi

# libdfcore.a 改动后 SwiftPM 不会自动重新链接
find app/.build -name 'DevelopFilmPackageTests.xctest' -maxdepth 4 -prune -exec rm -rf {} + 2>/dev/null || true
# 优化构建: 未优化时, 自检里的打光与人脸几何要慢几十倍
swift build --package-path app -c release --build-tests -Xswiftc -enable-testing

HOME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/df-test.XXXXXX")
trap 'rm -rf "$HOME_DIR"' EXIT
mkdir -p "$HOME_DIR/Pictures" "$HOME_DIR/Library"
# 性能基准由 scripts/bench.sh 单独跑
[[ $# -gt 0 ]] || set -- --skip DevelopFilmBench
DEVELOPFILM_HOME="$HOME_DIR" CFFIXED_USER_HOME="$HOME_DIR" swift test --package-path app -c release --skip-build -Xswiftc -enable-testing "$@"
