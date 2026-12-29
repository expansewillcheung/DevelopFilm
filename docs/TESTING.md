# 测试与 Xcode 调试

## 第一次在 Mac 上跑（约 15 分钟）

需要 Apple 芯片、macOS 27、Xcode 27、Rust。安装步骤见 [README](../README.md#编译)。

```bash
git fetch && git checkout claude/wizardly-babbage-cr24rs && git pull
scripts/build.sh --xcode
```

这条命令会编译 Rust 核心与着色器，下载测试照片（约 60 MB），然后打开 Xcode。等包解析完成后：

1. 顶部方案选 **DevelopFilm**，目标选 **My Mac**
2. **⌘U** 运行全部测试
3. **⌘R** 运行应用，按下面的清单逐项看

> **⌘R 用的是测试图库** `/tmp/DevelopFilm-debug`，不会碰你的真实照片库。它由方案里的环境变量 `DEVELOPFILM_HOME` 指定；想调试真实图库，在 Product › Scheme › Edit Scheme › Run › Arguments 里取消勾选。想从空图库重新开始，删除那个文件夹即可。

| 遇到的情况 | 处理 |
|---|---|
| 提示找不到 `default.metallib` | 运行 `scripts/build.sh --prepare` |
| 链接时提示找不到 `dfcore` | 同上 |
| 改了 Rust 或 `.metal` 没有生效 | 同上，然后重新 ⌘R |
| 提示缺少 Metal 工具链 | `xcodebuild -downloadComponent MetalToolchain` |
| 有用例显示「跳过」 | 照片没下载全，运行 `scripts/fetch-testdata.sh` |

## 真机检查清单

自动测试跑在没有神经引擎的虚拟 Mac 上，下面这些只有真机能确认。把 `build/testdata/photos` 整个拖进应用开始。

**A. 分析与选片（最需要看，阈值都是估值）**

- [ ] ⌘U 里的 `testPortraitFace` 与 `testNoFalseFaces` 通过。控制台会打印每张脸的睁眼与视线数值
- [ ] 三张 `burst` 归为一组，`burst-2-blur` 建议淘汰，另两张只留一张
- [ ] `over` 不建议选中，`under` 标为欠曝
- [ ] `portrait-4`（纯白背景）没有被误判为过曝
- [ ] `earth-limb`、`night-launch`、`aurora`（本来就暗）没有被建议淘汰
- [ ] `people-backs`（只有背影）没有识别出人脸，也没有报闭眼
- [ ] 人物页：`portrait-3` 与 `portrait-4` 归为一人（虚拟机上已能做到）；`portrait-1` 与 `portrait-2` 理想情况也归为一人，但没装[人脸识别模型](../README.md#可选人脸识别模型)时很可能分成两人
- [ ] 给人物命名，在设置里重新分析，名字还在

**B. RAW**

- [ ] 打开两张 `.NEF`，信息里的解码器显示 Apple RAW 9。首次可能要联网下载资源，期间会先用旧版解码
- [ ] `iss042e297200` 是极光夜景：拉高阴影，看暗部噪点与偏色
- [ ] 换成自己相机的 RAW 再看一遍。测试照片里没有佳能、索尼、富士

**C. 修图与胶片**

- [ ] `beach-daylight` 依次试几种胶片，切换流畅，颜色合理
- [ ] `apollo-film` 是真实反转片扫描，可与 Velvia、Ektachrome 等的模拟效果对照
- [ ] `sunset` 按 ⌘E 自动调整，晚霞没有被「校正」成灰白
- [ ] `portrait-1` 自动美颜的三个档位都自然，背景直线不弯
- [ ] `portrait-3` 自动美颜后，白色衣物没有被当成皮肤处理
- [ ] 天空蒙版用在 `beach-daylight` 与 `sunset`，边缘干净
- [ ] 在单张查看（不进编辑）时按 ⌘E，再按 ⌘Z，能撤销

**D. 导出与大图**

- [ ] 打开 `stress/portrait-82mp.jpg`，拖动滑块不卡。导出全尺寸时看活动监视器的内存峰值
- [ ] 导出 `edge/edge-location.jpg`，关闭「保留拍摄地点」，用预览 › 工具 › 显示检查器确认没有 GPS 和城市名
- [ ] 导出 HEIF 与 Display P3，在「照片」里颜色一致

**E. 数据安全**

- [ ] 编辑后立刻 ⌘Q，重新打开后编辑还在
- [ ] 设置 › 存储：立即备份，再改几张照片，恢复备份后回到之前的状态
- [ ] 只选 RAW 或关闭 RAW+JPEG 合并后删除 RAW，清空应用废纸篓，同名 JPEG 还在

发现问题时，请记下照片文件名、操作步骤和截图。崩溃报告在「控制台」App › 崩溃报告。

## 自动测试一览

| 层 | 命令 | 覆盖 | 需要 |
|---|---|---|---|
| Rust | `cargo test --release --manifest-path core/Cargo.toml` | 图库、选片、自动调整、胶片与参考实现对照 | 任何系统 |
| 单元测试 | Xcode ⌘U | 见下表 | macOS 27 |
| 自检 | `scripts/build.sh --test` | GPU 与 CPU 对照、分块接缝、各阶段耗时 | macOS 27 |
| 界面巡检 | 见下 | 真实启动应用，走完导入、选片、编辑、导出与异常情况，并截图 | macOS 27 |
| 图标名 | `scripts/check-symbols.sh` | SF Symbols 名称是否存在 | macOS |

单元测试在 `app/Tests/DevelopFilmTests`：

| 文件 | 内容 |
|---|---|
| `CatalogTests` | 导入、标记、RAW+JPEG 成对删除、找回文件、备份与坏备份、五万张查询 |
| `EditTests` | 编辑存取与损坏字段、几何变换、胶片目录 |
| `ImagingTests` | 特殊格式、方向、坏文件、地点泄露、各导出格式、全部照片套胶片、大图导出 |
| `AnalysisTests` | 连拍归组与选片建议；人脸（只在真机运行） |
| `UndoTests` | 单张查看时的撤销与重做 |

单元测试使用临时图库，不会读写真实照片库。

运行界面巡检：

```bash
scripts/build.sh && scripts/fetch-testdata.sh
DEVELOPFILM_HOME=/tmp/df-tour DEVELOPFILM_TOUR="$PWD/build/testdata/photos" \
DEVELOPFILM_TOUR_OUT=/tmp/df-shots build/DevelopFilm.app/Contents/MacOS/DevelopFilm
open /tmp/df-shots
```

## 持续集成

推送源码、测试或脚本时自动运行。Rust 测试在 Linux 上，其余在 `xcode-27` 虚拟 Mac 上。macOS 机器按 10 倍计费，请攒够改动再推送；只改文档不会触发。巡检截图可在运行页面的 Artifacts 里下载，保留 3 天。

## 新增用例

- 纯逻辑放 Rust 或 `EditTests`，不依赖照片。
- 需要文件时，能小就小，放 `testdata/derived`，用 `TestData.small` 读取。大照片登记到 `testdata/photos.tsv`，用 `TestData.photo` 读取，缺失时自动跳过。
- 修 bug 时先写能重现的用例，注释以「回归:」开头，说明原来的错误表现。
