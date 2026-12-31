# 测试

需要 Apple 芯片、macOS 27、Xcode 27、Rust，安装步骤见 [README](../README.md#从源码编译)。只有 Rust 测试可以在其他系统上运行。

## 自动测试一览

| 层 | 命令 | 覆盖 |
|---|---|---|
| 全部单元测试 | `scripts/test.sh` | Rust 与 Swift，使用临时图库，不碰真实数据 |
| Rust | `cd core && cargo test --release` | 图库、选片、自动调整、LUT、胶片与上游对照 |
| 自检 | `scripts/build.sh --test` | GPU 对 CPU、JPEG 往返、各编辑字段、分块接缝、坏库恢复、地点清除、超大图、各阶段耗时 |
| 界面巡检 | [见下](#界面巡检) | 真实启动应用，走完导入、选片、编辑、撤销、导出与异常情况 |
| 图标名 | `scripts/check-symbols.sh` | SF Symbols 名称是否存在 |
| 核心性能 | `cd core && cargo run --release --example bench` | 胶片建表、自动分析、十万张图库 |

**这些测试没有覆盖的**

- 人脸归类、闭眼、视线、镜头污渍的准确度。自动测试只用人造数据检查逻辑
- 胶片颗粒、光晕等空间效果与上游是否一致
- 自检里「各编辑字段」只证明画面有变化，不证明变化正确
- 自检里的性能数字只打印，没有门槛。要比较版本请用[性能对照](#性能对照)

测试照片用 `scripts/fetch-testdata.sh` 下载（需要联网），清单与许可见 [TEST_DATA.md](TEST_DATA.md)；没有时相关用例会跳过。尚未修复的问题在用例里标为“预期失败”，见 [KNOWN_BUGS.md](KNOWN_BUGS.md)。

## 性能对照

```bash
scripts/bench.sh main .        # 第一个是基准，. 表示当前工作区
```

各版本交替跑多轮，并等机器空闲后才测量，结果写到 `build/bench/<时间>/report.md`。请接电源，关掉其他占用 CPU 或 GPU 的程序。

启动、大图库、打开与翻页另有分项基准，只打印数字，`scripts/bench.sh` 不会运行它们。先跑一次 `scripts/test.sh` 完成编译，再把 `T` 换成要测的一项：

```bash
T=ImagingBench/test20Open; H=$(mktemp -d); mkdir -p "$H/Pictures" "$H/Library"
DEVELOPFILM_HOME=$H CFFIXED_USER_HOME=$H MACOSX_DEPLOYMENT_TARGET=27.0 \
DEVELOPFILM_BENCH_CR3=<CR3 文件夹，只读> \
swift test --package-path app -c release --skip-build -Xswiftc -enable-testing --filter "$T"
```

| 用例 | 需要的变量 |
|---|---|
| `ImagingBench` | `DEVELOPFILM_BENCH_CR3`。`test60Hash` 打印解码、缩略图与导出的哈希，用来核对两个版本的画面是否一致 |
| `LibraryBenchTests` | `DEVELOPFILM_BENCH_LIBRARY=<数据库文件>`，不存在时先造一份十万条的，约 3 分钟 |
| `StartupBench/testLaunch` | `DEVELOPFILM_BENCH_STARTUP=1`、`DEVELOPFILM_BENCH_PHOTOS=50000`、`DEVELOPFILM_BENCH_LIBRARY`，图库文件不要与上一项共用 |

## 识别准确率

准确率目前**没有测过**，缺的是带标注的照片。工具已经备好：

```bash
DEVELOPFILM_HOME=/tmp/df-measure build/DevelopFilm.app/Contents/MacOS/DevelopFilm \
  --measure-faces <清单.jsonl> --out <新文件夹>
```

清单每行一张图：

```json
{"path": "a.jpg", "faces": [{"box": [0.3, 0.2, 0.2, 0.3], "eyes": "open", "looking": true, "identity": "甲"}]}
```

`box` 是左、上、宽、高，按图像宽高归一化到 0–1。没有的标注可以省略。`--measure-faces-check` 用已知答案检查统计代码本身。

## 用自己的 RAW 验证

```bash
DEVELOPFILM_HOME=/tmp/df-raw DEVELOPFILM_RAW_SAMPLES=<文件夹> \
build/DevelopFilm.app/Contents/MacOS/DevelopFilm --self-test
```

照片只读取，不修改。

## 界面巡检

```bash
DEVELOPFILM_HOME=/tmp/df-tour \
DEVELOPFILM_TOUR=<照片文件夹> \
DEVELOPFILM_TOUR_OUT=/tmp/df-out \
DEVELOPFILM_TOUR_NOSHOT=1 \
build/DevelopFilm.app/Contents/MacOS/DevelopFilm
```

| 变量 | 作用 |
|---|---|
| `DEVELOPFILM_HOME` | 必填。使用独立图库，不碰真实照片库 |
| `DEVELOPFILM_TOUR` | 照片文件夹；设为 `open` 时只检查「打开方式」启动 |
| `DEVELOPFILM_TOUR_OUT` | 必填。导出文件与截图的存放位置 |
| `DEVELOPFILM_TOUR_NOSHOT` | 设了就不截图，不需要屏幕录制权限。设成 `0` 也算设了 |

照片文件夹里要有 `burst-1.jpg`、`burst-2-blur.jpg`、`burst-3.jpg`、`over.jpg`，以及一对同名的 RAW 与 JPEG，否则对应的检查会失败。连拍样片要写入相机机型，没有机型的照片不按连拍归组。制作方法见 [`build.yml`](../.github/workflows/build.yml) 的「准备巡检照片」。

`\` 与 `⌘\` 的按键检查要求应用在最前面。锁屏时会跳过并说明，要解锁后再跑一遍。

全部通过时退出码为 0，有失败时为 1，缺少必填变量时为 2。

## 持续集成

推送 `app/Sources`、`core`、`scripts` 或工作流文件时自动运行，其他情况可以在 Actions 页手动触发。只改文档、`app/Package.swift`、`app/Info.plist` 或 `app/Resources` 不会触发。

运行环境是没有神经引擎的虚拟 Mac，所以下面这些要在真机上看。

## 真机检查清单

**A. 分析与选片**（阈值都是估值，最需要看）

- [ ] 连拍归为一组，糊的一张建议淘汰，其余只留一部分
- [ ] 闭眼、看向别处的照片有对应提示，正常照片没有
- [ ] 夜景、雪景、雾天、纯白背景人像没有被误判
- [ ] 只有背影的照片没有识别出人脸，也没有提示闭眼
- [ ] 同一人的照片归到一起，不同人没有混在一起
- [ ] 命名、合并、更正人物后重新分析，结果还在

**B. RAW**

- [ ] 信息里的解码器显示 Apple RAW 9。首次可能要联网下载资源，期间先用旧版
- [ ] 高感光度照片拉高阴影，看暗部噪点与偏色
- [ ] 用自己的相机机型各试一张

- [ ] 佳能 CR3：ISO 1600 以上、C-RAW 与裁切模式各试一张，这些还没有验证过
- [ ] 连续快速翻看几十张 RAW，应用不卡住

**C. 修图与胶片**

- [ ] 依次试几种胶片，切换流畅，颜色合理
- [ ] 日落照片自动调整后没有被校正成灰白
- [ ] 自动美颜三档都自然，背景直线不弯，浅色衣物没有被当成皮肤
- [ ] 天空蒙版边缘干净
- [ ] 不进编辑时按 ⌘E，再按 ⌘Z 能撤销

- [ ] 六种一键布光光位正确，脸上明暗自然，头发与手的边缘没有锯齿
- [ ] 套上胶片后再调灯光，画面立即更新；导出与预览一致

**D. 导出与大图**

- [ ] 打开 8000 万像素以上的照片，拖动滑块不卡，全尺寸导出时内存正常
- [ ] 关闭「保留拍摄地点」导出，用预览的检查器确认没有 GPS 与城市名
- [ ] HEIF 与 Display P3 在「照片」里颜色一致

- [ ] 限制长边时输入新数值后直接点「导出」，导出尺寸是新输入的数值
- [ ] 导出位置的硬盘没接上时，「导出」不可用并有说明；接上后恢复可用

**E. 菜单与快捷键**

- [ ] 在搜索框或滑块的数值框里按 ⌘⌫，只删文字，照片不会移到废纸篓
- [ ] 在网格里选几张照片，再到「人物」页或设置窗口，「移到废纸篓」等照片命令不可用
- [ ] 主窗口在前但没有选照片时，「导入…」可用
- [ ] 查看单张时按 ⇧⌘K 直接进入选片，按 ⌘+ 与 ⌘− 缩放照片
- [ ] 按 ⌘\ 后松开，仍停在原图；再按一次恢复。单按住 `\` 时，松开就恢复

**F. 数据安全**

- [ ] 编辑后立刻 ⌘Q，重新打开后编辑还在
- [ ] 立即备份，改几张照片，恢复后回到备份时的状态
- [ ] 分析时拔掉外置硬盘，照片没有被建议淘汰；接回后自动补上
- [ ] 关闭 RAW+JPEG 合并后只删除 RAW，同名 JPEG 还在

发现问题时请记下照片文件名与操作步骤。崩溃报告在「控制台」App 的「崩溃报告」里。

## 新增用例

- 纯逻辑放在 Rust 里，不依赖照片。
- 新的编辑字段加进 `SelfTest.swift` 的「各编辑字段」。
- 修 bug 时先写能重现的用例，再修。
