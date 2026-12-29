# DevelopFilm

macOS 原生的胶片显影与照片管理应用。用法接近「照片」App：导入、挑选、修图、导出，胶片效果由光谱模型实时计算。

## 编译

需要 Apple 芯片的 Mac、macOS 27 或更新版本、Xcode 27。

```bash
# 1. 首次准备
sudo xcode-select -s /Applications/Xcode.app      # 指向 Xcode 27
xcodebuild -downloadComponent MetalToolchain      # Metal 编译器, Xcode 27 需单独下载
curl https://sh.rustup.rs -sSf | sh               # 已装 Rust 可跳过
source "$HOME/.cargo/env"

# 2. 取代码
git clone https://github.com/expansewillcheung/DevelopFilm.git
cd DevelopFilm
git checkout claude/gallant-faraday-i0xvlx

# 3. 编译并启动
scripts/build.sh --run
```

产物是 `build/DevelopFilm.app`，可以拖进「应用程序」。`scripts/build.sh --test` 会在编译后运行自检：用 GPU 结果对照 CPU 参考实现，并打印各阶段耗时。

想在 Xcode 里调试：先运行一次 `scripts/build.sh`，再打开 `app/Package.swift`。着色器由脚本编译，改了 `.metal` 要重新运行脚本。

应用只有本机临时签名。发给别人使用需要 Developer ID：`SIGN_IDENTITY="Developer ID Application: …" scripts/build.sh`，然后公证。

## 结构

| 位置 | 内容 |
|---|---|
| `core/` | Rust：胶片光谱引擎、SQLite 图库、选片评分与聚类、自动调整、缓存 |
| `app/Sources/DevelopFilm/Shaders` | Metal 着色器 |
| `app/Sources/DevelopFilm/Imaging` | RAW 解码、渲染、缩略图、导入导出 |
| `app/Sources/DevelopFilm/Analysis` | Vision / Core ML 分析 |
| `app/Sources/DevelopFilm/Library`、`Editor` | 界面 |

界面用 SwiftUI；十万张级的网格用 AppKit `NSCollectionView`，画布用 `MTKView`。UIKit 在 Mac 上只能通过 Catalyst 运行，所以没有采用。

## 数据位置

- 图库数据库、LUT、模型：`~/Library/Application Support/DevelopFilm/`
- 缩略图缓存：`~/Library/Caches/DevelopFilm/`，可在设置里限额或清空

编辑只写进数据库，不修改原文件。

## 可选：人脸识别模型

苹果没有公开人脸身份特征接口，默认用通用图像特征归类，精度有限。把 Core ML 人脸嵌入模型命名为 `FaceEmbedding.mlpackage` 或 `FaceEmbedding.mlmodelc`，放进 `~/Library/Application Support/DevelopFilm/Models/`，再到设置里重新分析即可。

## 许可

GPL-3.0-only。胶片模型移植自 [spektrafilm](https://github.com/andreavolpato/spektrafilm)，其 profile 数据为 CC BY-SA 4.0。详见 [NOTICE.md](NOTICE.md)。
