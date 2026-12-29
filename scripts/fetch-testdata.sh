#!/bin/bash
# 下载无版权限制的测试照片 (约 60 MB), 来源与许可见 docs/TEST_DATA.md
#   scripts/fetch-testdata.sh [目标文件夹]     默认 build/testdata; 已有且校验一致的不重复下载
#     photos/  常规样片, 可整个拖进应用, 界面巡检也用它
#     stress/  21–82MP 大图, 看内存与导出
#     edge/    方向、CMYK、灰度、透明、1×1、超长图、带地点信息
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=${1:-build/testdata}
mkdir -p "$DEST"/{photos,stress,edge}
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
bad=0
while IFS=$'\t' read -r file sha url _; do
    [[ -z "$file" || "$file" == \#* ]] && continue
    to=$DEST/$file
    [[ -f "$to" && $(sum "$to") == "$sha" ]] && continue
    echo "  ↓ $file"
    # 地址里的个别字符 (如空格) 需要转义
    if ! curl -fsSL --retry 3 --connect-timeout 20 -o "$to.part" "${url// /%20}"; then
        echo "  ✗ 下载失败: $url" >&2; rm -f "$to.part"; bad=$((bad + 1)); continue
    fi
    if [[ $(sum "$to.part") != "$sha" ]]; then
        echo "  ✗ 校验不符 (对方可能换了文件): $file" >&2; rm -f "$to.part"; bad=$((bad + 1)); continue
    fi
    mv "$to.part" "$to"
done < testdata/photos.tsv
cp testdata/derived/edge-* "$DEST/edge/"
for f in testdata/derived/*; do [[ $(basename "$f") == edge-* ]] || cp "$f" "$DEST/photos/"; done
# HEIC 样片只能在 Mac 上生成
if command -v sips >/dev/null && [[ -f "$DEST/photos/coffee.png" && ! -f "$DEST/photos/coffee-heic.heic" ]]; then
    sips -s format heic "$DEST/photos/coffee.png" --out "$DEST/photos/coffee-heic.heic" >/dev/null
fi
[[ $bad == 0 ]] || { echo "有 $bad 个文件没有下载成功, 重新运行即可续传" >&2; exit 1; }
echo "✓ 测试照片在 $DEST"
