#!/bin/bash
# 输出某个版本的 Release 说明: 安装方法 + CHANGELOG.md 里对应的一节
#   scripts/release-notes.sh 0.7.0 <DMG 文件名> <SHA-256>
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$1 DMG=$2 SHA=$3
CHANGES=$(awk -v v="$VERSION" '/^## /{on = ($2 == v); next} on' CHANGELOG.md)
[[ -n "${CHANGES//[[:space:]]/}" ]] || { echo "错误: CHANGELOG.md 里没有 $VERSION 的更新记录" >&2; exit 1; }
cat <<EOF
## 安装

需要 Apple 芯片的 Mac 和 macOS 27。下载 \`$DMG\`，打开后把 DevelopFilm 拖进「应用程序」。

**首次打开**：这个安装包没有经过 Apple 公证，macOS 第一次会拦下它。先双击打开一次，再到「系统设置 › 隐私与安全性」，在「安全性」里点「仍要打开」并输入登录密码。之后可以正常双击打开。

SHA-256：\`$SHA\`

## 更新内容
$CHANGES
EOF
