# DevelopFilm

macOS 原生的胶片显影与照片管理应用。用法接近「照片」App：导入、挑选、修图、导出，胶片效果由光谱模型实时计算。

- **图库**：引用或拷贝导入，相册、搜索、RAW+JPEG 合并、每日自动备份
- **选片**：连拍归组，提示糊片、闭眼、曝光问题，并排对比
- **修图**：影调、曲线、HSL、分级、局部蒙版、裁剪、LUT、自动调整，全部不改原文件
- **胶片**：20 种胶片与 8 种相纸，含颗粒、光晕、偶联剂
- **人像**：磨皮、匀肤、脸型、液化、去瑕疵、自动美颜
- **导出**：JPEG、HEIF、16 位 TIFF、PNG，可隐藏拍摄地点

## 文档

| 文档 | 内容 |
|---|---|
| [docs/STATUS.md](docs/STATUS.md) | 完成度、已知问题、缺少的功能 |
| [docs/TESTING.md](docs/TESTING.md) | Xcode 调试、真机检查清单、自动测试 |
| [docs/TEST_DATA.md](docs/TEST_DATA.md) | 测试照片的来源与许可 |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 代码结构、渲染流程、如何添加功能 |
| [CHANGELOG.md](CHANGELOG.md) | 更新记录 |
| [TEST_REPORT.md](TEST_REPORT.md) | 最近一次测试结果 |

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

# 3. 编译并启动
scripts/build.sh --run
```

产物是 `build/DevelopFilm.app`，可以拖进「应用程序」。`scripts/build.sh --test` 会在编译后运行自检：用 GPU 结果对照 CPU 参考实现，并打印各阶段耗时。

## 在 Xcode 里调试与测试

```bash
scripts/build.sh --xcode      # 编译 Rust 与着色器, 下载测试照片 (约 60 MB), 打开 Xcode
```

然后 **⌘U** 测试，**⌘R** 运行。⌘R 使用独立的测试图库 `/tmp/DevelopFilm-debug`，不会碰真实照片库。改了 Rust 或 `.metal` 之后，要运行 `scripts/build.sh --prepare` 才会生效。

真机检查清单和常见问题见 [docs/TESTING.md](docs/TESTING.md)。

## 分发

应用只有本机临时签名。发给别人使用需要 Developer ID：`SIGN_IDENTITY="Developer ID Application: …" scripts/build.sh`，然后公证。

## 结构

| 位置 | 内容 |
|---|---|
| `core/` | Rust：胶片光谱引擎、SQLite 图库、选片评分与聚类、自动调整、缓存 |
| `app/Sources/DevelopFilm/Shaders` | Metal 着色器 |
| `app/Sources/DevelopFilm/Imaging` | RAW 解码、渲染、缩略图、导入导出 |
| `app/Sources/DevelopFilm/Analysis` | Vision / Core ML 分析 |
| `app/Sources/DevelopFilm/Library`、`Editor` | 界面 |
| `app/Tests` | 单元测试 |
| `testdata/`、`scripts/`、`tools/` | 测试照片清单、构建脚本、数据生成工具 |

界面用 SwiftUI；十万张级的网格用 AppKit `NSCollectionView`，画布用 `MTKView`。UIKit 在 Mac 上只能通过 Catalyst 运行，所以没有采用。

## 数据位置

- 图库数据库、LUT、模型：`~/Library/Application Support/DevelopFilm/`
- 缩略图缓存：`~/Library/Caches/DevelopFilm/`，可在设置里限额或清空

编辑只写进数据库，不修改原文件。数据库每天自动备份到图库文件夹下的 `Backups/`，保留最近 5 份，可在「设置 › 存储」恢复。备份不含照片原文件。

## 尚未在真机验证

自动检查跑在没有神经引擎的虚拟 Mac 上，以下部分只能在真机确认：

- Apple RAW 9 解码（虚拟机上自动回退到 RAW 7/8）；首次使用某机型可能需要联网下载系统资源
- Vision 人脸关键点、镜头污渍检测（虚拟机上使用旧版人脸检测后备）
- 闭眼、视线判断的阈值是估值，可能需要按实际照片调整

## 可选：人脸识别模型

苹果没有公开人脸身份特征接口，默认用通用图像特征归类，精度有限。把 Core ML 人脸嵌入模型命名为 `FaceEmbedding.mlpackage` 或 `FaceEmbedding.mlmodelc`，放进 `~/Library/Application Support/DevelopFilm/Models/`，再到设置里重新分析即可。

## 许可

GPL-3.0-only。胶片模型移植自 [spektrafilm](https://github.com/andreavolpato/spektrafilm)，其 profile 数据为 CC BY-SA 4.0。详见 [NOTICE.md](NOTICE.md)。
