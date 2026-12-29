# DevelopFilm 测试报告

- 日期：2026-12-29
- 被测版本：0.6.0（`main` @ `65f49f7`），以及修复分支 `cursor/fix-catalog-test-tmpdir-7642` @ `b77b96c`
- 对应 PR：https://github.com/expansewillcheung/DevelopFilm/pull/2

## 结论

发布版可以完整编译。Rust 单元测试、胶片对照测试、图标核对均通过。GPU 自检和界面巡检在 macOS 27 的 GitHub Actions 上通过。

本机调试环境是 macOS 26.6.2，应用最低系统版本是 27.0，因此本机无法启动 `--self-test` 和界面。

调试中发现并修复了一个测试缺陷：两个图库用例共用临时目录，`cargo test` 并行时会互相删库。修复后连续 10 次 `cargo test --release` 全部通过。该修复已包含在上述 PR 中，PR 的 CI 已通过。

## 环境

| 项目 | 本机调试机 | GitHub Actions `xcode-27` |
|---|---|---|
| 系统 | macOS 26.6.2（25G83） | macOS 27.0.1（26A434） |
| 架构 | arm64，Apple M5 Pro Virtual | arm64，Apple Paravirtual device |
| Xcode / SDK | Xcode 27.2，macOS SDK 27.2 | 镜像 `xcode-27-arm64` 20261216.0451.1 |
| Metal | 32023.922 | 32023.921 |
| Rust | 1.98.1 | CI 未跑 `cargo test` |
| Swift | 6.4.2 | 随 Xcode 27 |

应用产物：`build/DevelopFilm.app`，Mach-O 最低系统版本 27.0，临时签名。

## 本机结果

| 项目 | 命令 | 结果 |
|---|---|---|
| 发布编译 | `scripts/build.sh` | 通过。Rust 核心、Metal 着色器、Swift 发布版均成功，产物已打包签名 |
| 图标名 | `scripts/check-symbols.sh` | 通过。80 个图标，不存在：无 |
| Rust 测试 | `cd core && cargo test --release` | 修复后通过。26 个单元测试 + 4 个胶片对照测试 |
| 胶片对照 | `matches_reference_implementation` | 最大误差 0.347/255，平均 0.0353/255，792 个样本 |
| GPU 自检 | `DevelopFilm --self-test` | 未执行。进程在加载时退出，退出码 134 |
| 界面巡检 | `DEVELOPFILM_TOUR` | 未执行。原因同上 |

本机启动失败信息：

```text
dyld: Symbol not found: _$s7SwiftUI12TupleContentVyxxQp_QPGAA07ToolbarD0AARvzAaERzlMc
Referenced from: DevelopFilm (built for macOS 27.0 which is newer than running OS)
Expected in: /System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftUI
```

编译警告（不阻断构建，本机与 CI 一致）：

1. `app/Sources/CDFCore/include/dfcore.h:26`：`DFFilmView` 指针缺少空值标注
2. `app/Sources/DevelopFilm/Core/Tour.swift:230`：`importItems` 返回值未使用
3. `app/Sources/DevelopFilm/Imaging/ThumbnailService.swift:40`：`@Sendable` 闭包捕获了非 Sendable 的 `NSString`；当前语言模式是 Swift 5，升到 Swift 6 会变成错误

## 发现的问题

### 图库测试并行时互相删库（已修复）

`cargo test --release` 默认并行。修复前，`catalog::tests::backup_and_relocate` 会失败，单独跑则通过。

原因：`backup_and_relocate` 与 `edits_bump_version` 都调用 `open("b")`，临时目录都是 `dfcat-b-<pid>`。一个用例结束时 `Drop` 会删掉另一个正在使用的数据库。失败表现包括：

- `unable to open database file: .../dfcat-b-<pid>/c.db`
- `disk I/O error`
- `No such file or directory (os error 2)`

修复：每次 `open()` 生成唯一临时目录；`edits_bump_version` 改用标签 `e`。修复后连续 10 次全量 `cargo test --release` 通过。随后单独复测一次，26 + 4 项仍全部通过。

CI 工作流目前不跑 `cargo test`，所以这个问题不会被现有 GitHub Actions 拦住。

## GitHub Actions 结果

PR #2 的 `build / mac` 于 2026-12-29 16:18–16:21（新加坡时间）完成，结论为成功。

运行记录：https://github.com/expansewillcheung/DevelopFilm/actions/runs/52480248393

| 步骤 | 结果 | 耗时 |
|---|---|---|
| 构建 `scripts/build.sh` | 通过 | 约 1 分 34 秒 |
| 自检 `--self-test` | 全部通过 | 约 12 秒 |
| 图标名 | 80 个图标，不存在：无 | 约 12 秒 |
| 界面巡检 | 巡检通过 | 约 50 秒 |

同日 16:04–16:06（新加坡时间），`main` @ `65f49f7` 的同一套 CI 也已通过。

### GPU 自检摘要

设备：Apple Paravirtual device。

- 20 种胶片、8 种相纸；GPU 与 Rust 参考实现对照全部通过。最大偏差出现在 Kodak Vision3 250D：0.49/255，平均 0.054/255
- 未编辑 JPEG 往返：最大 0.22/255
- 直方图计数 4096
- 输出无 NaN/Inf
- 各编辑字段均产生可见变化
- 胶片强度 0 等于原片：最大 0.2/255
- 分块导出尺寸 3600×2400，与整幅渲染相差最大 1.0/255，平均 0.000
- 清晰度：清晰 0.80，模糊 0.00
- 性能（GPU 毫秒，2880×1920 输出，24MP 原图）：仅输出 13.72，影调 14.58，裁剪+影调 16.11，磨皮+影调 13.51，胶片+影调 21.71；24MP 分块导出含编码 2121 ms

### 界面巡检摘要

- 导入 16 张，失败 0；分析完成
- 网格 15 张（RAW+JPEG 已合并），人物 2 位
- 三连拍归为一组；糊片建议淘汰；组内只建议保留一张清晰的；过曝不建议选中
- RAW 解码：`iss030e122639.NEF` 使用 Apple RAW 7，`RAW_CANON_5DMARK2_PREPROD.CR2` 使用 Apple RAW 8
- 拖动滑块：43 帧/秒，主线程最长停顿 51 ms，GPU 1.8 ms，单帧总延迟中位 22.8 ms
- 整次拖动一步撤销；自动调整、胶片预览、人像识别、自动美颜通过
- 美颜范围：脸部平均变化 2.59，背景 0.03（1/255）
- 导出 jpeg / heif / tiff16 / png / original 通过
- 异常情况：坏文件、残缺照片、原文件丢失、找回移动文件、导出重名、目标不可写、图库备份、数据库损坏后自动恢复，均通过
- 大图库载入 50017 张 85 ms；滚动 120 步，主线程最长停顿 20 ms；释放缓存后内存 711 MB，显存 90 MB
- 「打开方式」冷启动有主窗口，并弹出导入面板

巡检日志里有一条 `窗口截图退出码 1, 整屏 1`。这出现在「打开方式」冷启动步骤，该项检查本身通过。虚拟机上的窗口截图没有成功，不影响巡检结论。

## 尚未覆盖

与 README 一致，以下项目需要真机确认，本次虚拟机结果不能代替：

- Apple RAW 9 解码（虚拟机回退到 RAW 7/8）
- Vision 人脸关键点、镜头污渍检测（虚拟机使用旧版人脸检测后备）
- 闭眼、视线判断阈值
- 带神经引擎的真机性能与分析路径

本机 macOS 26.6.2 也无法替代 macOS 27 上的启动、自检和界面验证。
