#!/bin/bash
# 性能对照: 用同一套基准分别测几个版本, 交替多轮, 给出变快/变慢的结论
#   scripts/bench.sh                        当前工作区 对照 origin/main
#   scripts/bench.sh main HEAD              任意两个 (或更多) 提交; 第一个是基准, "." 表示当前工作区 (含未提交改动)
#   ROUNDS=7 scripts/bench.sh main .        轮数, 默认 5
#   WAIT=300 …                              每次测量前最多等多少次 (每次约 15 秒), 默认 40
#   FORCE=1 …                               机器忙时也测, 结果会标为不可靠
# 结果写到 build/bench/<时间>/report.md 与 results.json。请接电源, 关掉其他占 CPU/GPU 的程序。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
command -v cargo >/dev/null || export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=27.0
ROUNDS=${ROUNDS:-5}
[[ $# -gt 0 ]] || set -- origin/main .
WORK=$ROOT/build/bench
OUT=$WORK/$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT"
HOMES=$(mktemp -d "${TMPDIR:-/tmp}/df-bench.XXXXXX")
trap 'rm -rf "$HOMES"' EXIT

# 其他进程合计占用的 CPU (%), 取 3 秒
others() { top -l 2 -s 3 -n 0 | awk '/CPU usage/ {u=$3; s=$5} END {gsub("%","",u); gsub("%","",s); print u+s}'; }

DIRS=(); NAMES=()
for ref in "$@"; do
    if [[ $ref == . ]]; then sha=$(git rev-parse --short HEAD); [[ -z $(git status --porcelain -- app/Sources core/src core/data) ]] || sha+=-dirty
    else sha=$(git rev-parse --short "$ref^{commit}"); fi
    dir=$WORK/src-$sha
    echo "▸ 准备 $ref ($sha)"
    mkdir -p "$dir"
    # 只要源码, 不建 git 工作区; 保留已编译的产物, 再次对照时很快
    if [[ $ref == . ]]; then tar -cf "$OUT/src.tar" --exclude app/.build --exclude core/target app core scripts
    else git archive -o "$OUT/src.tar" "$ref" app core scripts; fi
    rm -rf "$dir/app/Sources" "$dir/app/Tests" "$dir/core/src"
    tar -xf "$OUT/src.tar" -C "$dir"; rm "$OUT/src.tar"
    # 用当前版本的基准代码, 各版本跑的内容才完全一样
    rm -rf "$dir/app/Tests"; mkdir -p "$dir/app/Tests"
    cp -R app/Tests/TestHarness "$dir/app/Tests/"
    # 分项基准 (启动、图库、看图) 用到新版本才有的接口, 不能叠加到旧版本
    mkdir -p "$dir/app/Tests/DevelopFilmBench"; cp app/Tests/DevelopFilmBench/BenchTests.swift "$dir/app/Tests/DevelopFilmBench/"
    python3 scripts/bench-report.py --patch "$dir/app/Package.swift"
    (
        cd "$dir"
        (cd core && cargo build --release --lib --locked --offline --quiet)
        mkdir -p build/shaders; AIR=()
        for f in app/Sources/DevelopFilm/Shaders/*.metal; do
            o=build/shaders/$(basename "$f" .metal).air; AIR+=("$o")
            xcrun -sdk macosx metal -std=metal4.0 -O2 -ffast-math -mmacosx-version-min=27.0 -I app/Sources/CDFCore/include -c "$f" -o "$o"
        done
        xcrun -sdk macosx metallib "${AIR[@]}" -o build/shaders/default.metallib
        find app/.build -name '*.xctest' -maxdepth 4 -prune -exec rm -rf {} + 2>/dev/null || true
        swift build --package-path app -c release --build-tests -Xswiftc -enable-testing 2>&1
    ) > "$OUT/build-$sha.log" || { tail -30 "$OUT/build-$sha.log" >&2; echo "错误: $ref 编译失败, 基准用到的接口可能已改名" >&2; exit 1; }
    DIRS+=("$dir"); NAMES+=("$sha")
done

# 等到没有别的程序抢 CPU; 每一次测量前都等, 中途变忙也不会混进结果
idle() {
    for _ in $(seq "${WAIT:-40}"); do
        busy=$(others)
        [[ -z "${FORCE:-}" ]] || return 0
        awk "BEGIN{exit !($busy < 15)}" && return 0
        sleep 12
    done
    echo "错误: 机器一直很忙 (CPU 占用 $busy%), 没有测完。稍后重试, 或加 FORCE=1 (结果不可靠)" >&2
    exit 3
}
echo "▸ 编译完成, 等机器空闲"

RAW=$ROOT/build/testdata/photos/iss030e122639.NEF
FACE=$ROOT/build/testdata/photos/portrait-1.jpg
for ((r = 1; r <= ROUNDS; r++)); do
    for ((k = 0; k < ${#DIRS[@]}; k++)); do
        i=$(((k + r - 1) % ${#DIRS[@]})) # 每轮换先后, 抵消发热与缓存的影响
        h=$HOMES/$r-$i; mkdir -p "$h/Pictures" "$h/Library"
        idle
        echo "▸ 第 $r/$ROUNDS 轮 ${NAMES[$i]} (测前 CPU 占用 $busy%)"
        # 编号在前: 同一提交测两遍 (看噪声) 时不会混在一起
        f=$OUT/$i-${NAMES[$i]}-$r
        echo "{\"name\":\"_busy\",\"unit\":\"%\",\"samples\":[$busy]}" > "$f.jsonl"
        (cd "${DIRS[$i]}" && DEVELOPFILM_HOME=$h CFFIXED_USER_HOME=$h DEVELOPFILM_BENCH_OUT=$f.jsonl DEVELOPFILM_BENCH_RAW=$RAW DEVELOPFILM_BENCH_FACE=$FACE \
            swift test --package-path app -c release -Xswiftc -enable-testing --skip-build --filter 'DevelopFilmBench\.BenchTests' ${BENCH_ARGS:-}) > "$f.log" 2>&1 || { grep -E "error:|Fatal" "$f.log" | head >&2; echo "错误: 基准没有跑完, 见 $f.log" >&2; exit 1; }
        rm -rf "$h"
    done
done
python3 scripts/bench-report.py "$OUT"
