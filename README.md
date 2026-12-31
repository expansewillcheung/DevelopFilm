# DevelopFilm

macOS 原生的胶片显影与照片管理应用。用法接近「照片」App：导入、挑选、修图、导出。胶片效果不是滤镜，而是按胶片和相纸的光谱数据计算出来的。

所有处理都在本机完成，编辑不修改原文件。

## 能做什么

- **图库**：引用或复制导入 RAW、JPEG、HEIF、TIFF、PNG；相簿、搜索、筛选、评分；同名 RAW 与 JPEG 合并显示；数据库自动备份与损坏恢复
- **选片**：连拍归组，提示模糊、闭眼、视线偏离、过曝与欠曝，给出建议，由你决定是否接受
- **自动选图**：按张数或比例从一批照片里挑出最好的，兼顾连拍、相近画面与每个人物，应用前可以逐张增减
- **人物**：自动归类人脸，可命名、合并、更正，都能撤销
- **修图**：影调、色彩、曲线、颜色混合、颜色分级、局部蒙版、裁剪、LUT、自动调整、参考图匹配
- **虚拟打光**：最多 8 盏可拖动的灯，六种一键布光，光影随人物起伏
- **胶片**：20 种胶片、8 种相纸，含颗粒、光晕与偶联剂；可推冲、减冲，成片可选印相、底片扫描或观片台
- **人像**：磨皮、匀肤、脸型、五官、液化、祛瑕、自动美颜
- **导出**：JPEG、HEIF（10 位）、16 位 TIFF、PNG、原始文件；可去掉拍摄地点

佳能 EOS R6 Mark III 的 CR3 做过实拍验证，见[RAW 支持](docs/USER_GUIDE.md#raw-支持)。接下来的方向见[路线图](ROADMAP.md)。

## 安装

需要 Apple 芯片的 Mac 和 macOS 27 或更新版本。

1. 从 [Releases](https://github.com/expansewillcheung/DevelopFilm/releases) 下载 DMG。那里还没有安装包时，请[从源码编译](#从源码编译)
2. 打开 DMG，把 DevelopFilm 拖进「应用程序」

应用没有经过苹果公证。如果安装包是从网上下载的，macOS 首次打开时会拦截，请到「系统设置 › 隐私与安全性」点「仍要打开」。自己编译的不受影响。

## 从源码编译

另需 Xcode 27 和 Rust。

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

产物是 `build/DevelopFilm.app`，可以拖进「应用程序」。

| 命令 | 作用 |
|---|---|
| `scripts/build.sh` | 编译并打包应用 |
| `scripts/build.sh --run` | 编译后启动 |
| `scripts/build.sh --test` | 编译后运行自检：GPU 结果对照 CPU 参考实现，并打印耗时 |
| `scripts/dmg.sh` | 编译并生成 `build/DevelopFilm-<版本>.dmg` |

默认使用本机临时签名。要发给别人使用，请用自己的 Developer ID 签名，再自行公证：

```bash
SIGN_IDENTITY="Developer ID Application: …" scripts/dmg.sh
```

## 快速上手

1. 按 ⇧⌘I 或把文件夹拖进窗口，确认后导入。默认只记录位置，不移动照片。
2. 按 ⇧⌘K 进入选片。P 选中，X 淘汰，1–5 评分。
3. 选一张按 ⌘D 编辑，⌘E 自动调整，再到「胶片」里挑一种。
4. 按 ⇧⌘E 导出。

完整说明见[使用手册](docs/USER_GUIDE.md)，快捷键可在应用里按 ⌘/ 查看。

## 使用前请了解

- **准确度没有验证过。** 人脸检测、同一人归类、闭眼和视线判断都没有用带标注的照片测过，阈值是估值，建议只供参考。应用不会自动淘汰或删除照片。
- **「永久删除」会移走原文件。** 对引用导入的照片也一样，文件会进系统废纸篓。只想从图库去掉，请选「仅从图库移除」。
- **备份不含照片。** 自动备份只包含图库数据库，而且和图库在同一块硬盘上。照片请另行备份。
- **RAW 效果取决于系统。** 解码由 Apple RAW 完成，机型支持随 macOS 而定。佳能 C-RAW、裁切模式和 ISO 1600 以上没有验证过。
- **打光是推算出来的。** 立体起伏由蒙版和五官估计，不是真实深度，没有识别到主体时光会照在一张平面上。

其他限制见[现状与已知问题](docs/STATUS.md)。

## 数据位置

| 内容 | 位置 |
|---|---|
| 图库数据库、备份、LUT、模型 | `~/Library/Application Support/DevelopFilm/` |
| 复制导入的照片 | `~/Pictures/DevelopFilm/年/月-日/` |
| 缩略图缓存 | `~/Library/Caches/DevelopFilm/`，默认上限 5 GB，可在设置里调整 |

## 文档

| 文档 | 内容 |
|---|---|
| [使用手册](docs/USER_GUIDE.md) | 各项功能、快捷键、常见问题 |
| [现状与已知问题](docs/STATUS.md) | 完成度、验证情况、限制 |
| [路线图](ROADMAP.md) | 正在做的与建议做的 |
| [胶片引擎](docs/FILM_ENGINE.md) | 计算流程、胶片清单、验证范围 |
| [架构说明](docs/ARCHITECTURE.md) | 代码结构、数据流、如何添加功能 |
| [测试](docs/TESTING.md) | 自动测试与真机检查清单 |
| [更新记录](CHANGELOG.md) · [测试报告](TEST_REPORT.md) | 各版本改动、最近一次测试结果 |

## 许可

代码以 GPL-3.0-only 发布，见 [LICENSE](LICENSE)。

胶片模型移植自 Andrea Volpato 的 [spektrafilm](https://github.com/andreavolpato/spektrafilm)（GPLv3）。胶片与相纸数据 `core/data/film.bin` 由其 profile 转换而来，继续以 CC BY-SA 4.0 授权。详见 [NOTICE.md](NOTICE.md)。

胶片与相纸名称是各自权利人的商标，仅用于说明所模拟的材料。
