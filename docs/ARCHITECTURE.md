# 架构说明

给要改代码的人看。使用方法见[使用手册](USER_GUIDE.md)，测试见 [TESTING.md](TESTING.md)，胶片部分见 [FILM_ENGINE.md](FILM_ENGINE.md)。

## 总览

```
SwiftUI / AppKit 界面        Library/  Editor/
        │
LibraryStore · EditSession   图库状态 · 单张编辑状态 (都在主线程)
        │
        ├── Imaging/         RAW 解码 · Metal 渲染 · 缩略图 · 导入 · 导出
        ├── Analysis/        Vision / Core ML 分析队列 · 人脸 · 蒙版
        └── Core/Catalog     图库调用的 Swift 封装
                │  C ABI (CDFCore/include/dfcore.h)
        core/ (Rust 静态库)  SQLite 图库 · 胶片光谱引擎 · 选片 · 自动调整 · 缓存清理
```

**为什么分两种语言**：与平台无关、需要数值对照的部分用 Rust，可以在其他系统上测试；界面与苹果框架（Core Image RAW、Vision、Metal）用 Swift。

界面以 SwiftUI 为主；十万张级的网格用 AppKit `NSCollectionView`，画布用 `MTKView`。UIKit 在 Mac 上只能通过 Catalyst 运行，所以没有采用。

| 位置 | 内容 |
|---|---|
| `core/` | Rust 核心与胶片数据 |
| `app/Sources/CDFCore` | C 头文件：Rust 接口与 Swift、Metal 共用的常量结构 |
| `app/Sources/DevelopFilm/Core` | 图库封装、编辑模型、备份、胶片表、自检与巡检 |
| `app/Sources/DevelopFilm/Imaging` | RAW 解码、渲染、缩略图、导入导出 |
| `app/Sources/DevelopFilm/Analysis` | 分析队列、人脸、蒙版与祛瑕 |
| `app/Sources/DevelopFilm/Library`、`Editor` | 界面 |
| `app/Sources/DevelopFilm/Shaders` | Metal 着色器 |
| `scripts/`、`tools/` | 构建与检查脚本、胶片数据生成 |

Swift 没有第三方依赖。Rust 直接依赖 `rusqlite`、`serde`、`serde_json`，在 macOS 上使用系统自带的 SQLite。

## Rust 核心

| 文件 | 职责 |
|---|---|
| `catalog.rs` | SQLite 图库，读写各一个连接。网格查询返回定长 `Cell`，不经过 JSON |
| `film.rs` `data.rs` `color.rs` | 光谱胶片引擎与 CPU 参考实现 |
| `cull.rs` | 评分、连拍归组、人脸聚类 |
| `auto.rs` | 自动影调、曝光诊断、胶片推荐、自动美颜、追色 |
| `lut.rs` `cache.rs` | `.cube` 解析与曲线插值；缩略图缓存清理 |
| `ffi.rs` | C 接口 |

**接口约定**

- 图库操作走一个 JSON 入口 `df_catalog_call({"op": …})`。新增操作时，在 `catalog.rs` 的 `Op` 加一项并处理，再在 `Catalog.swift` 加一个方法。
- Rust 分配的内存必须用配对的 `df_*_free` 释放，数组要传回原来的数量。`df_film_view` 返回的指针随句柄存活。
- 会执行计算的入口都捕获 panic，出错时返回空值。`df_film_view` 与释放函数没有这层保护，不要传空指针给 `df_film_view`。
- `app/Sources/CDFCore/include/dfcore.h` 是指向 `core/include/dfcore.h` 的符号链接，只需改一处。但它与 `ffi.rs` 靠手工保持一致，改完必须跑自检。

**数据表**

| 表 | 内容 |
|---|---|
| `assets` | 照片路径、拍摄信息、评分标记、编辑 JSON、分析结果 |
| `prints` | 整张照片的特征向量，用于连拍归组 |
| `faces` `people` | 人脸与人物姓名 |
| `tags` `albums` `album_assets` `meta` | 主题标签、相簿、计数器 |

旧图库按 `PRAGMA user_version` 逐级升级。改表结构时加一级，不要改已有的级别。

## 从导入到导出

1. **导入**（`Importer`）：展开文件夹，8 路并发读元数据，全部读完后一次写库。
2. **分析**（`AnalysisQueue`）：每批 48 张、3 路并发，低电量或过热时降为 1 路。输入长边最大 1600，RAW 优先用内嵌预览。连续两次让应用崩溃的照片会跳过；读不到的照片等硬盘接回后重试。
3. **选片**（`cull.rs`）：队列清空或暂停后评分、归组、聚类。只写建议，不改标记。
4. **编辑**（`EditSession`）：停手 700 ms 后存库，切换照片、应用失去焦点或退出时立即保存。
5. **渲染**（`Renderer`）：预览、缩略图和导出共用一条路径。
6. **导出**（`Exporter`）：逐张处理，分块渲染，先写临时文件再改名。

## 渲染流程

`Renderer.encode` 按顺序执行，每一步都有缓存，只重算受影响的部分：

1. **几何**：裁剪、旋转、祛瑕、液化、脸型
2. **引导滤波底层**：供高光、阴影、清晰度等使用
3. **皮肤频段**：磨皮、匀肤
4. **显影**：影调与颜色，在线性 Rec.2020 场景光中进行
5. **柔光**：放在胶片之前，与真实拍摄一致
6. **胶片**：曝光 → 散射与光晕 → 偶联剂 → 显影与颗粒 → 相纸
7. **输出**：显示映射、锐化、暗角、色域收拢、曲线、LUT

中间纹理是 16 位浮点。预览的代理图长边为 2560 或 3840，放大超过它的精度才载入全尺寸。导出按 3072 像素分块（`renderFull`），重叠边最多 640 像素。单张纹理的边长上限是 16384。

输出在末端截到 0–1，所以画面与导出都是 SDR。

## CPU、GPU 与神经引擎

| 单元 | 承担的工作 |
|---|---|
| GPU（Metal，代码明确指定） | 全部渲染、直方图、清晰度统计；Core Image 解码也绑定同一个命令队列 |
| CPU | 胶片查找表、曲线与 LUT 解析、曝光统计、天空估计、数据库、缩略图写入 |
| 由系统决定 | RAW 9 解码、Vision 请求。代码没有指定计算单元 |
| 自备人脸模型 | Core ML，设为允许使用全部单元（`.all`） |

代码只检测有没有神经引擎，没有强制使用它。没有神经引擎时（例如虚拟机）：不用 RAW 9，人脸检测换成 `CIDetector`，镜头污渍检测跳过，视线判断不起作用。

<!-- 待补:film-accel 逐项实测各阶段运行在哪个单元、耗时, 以及优化后的改动 -->

## RAW 解码

使用 `CIRAWFilter`，去马赛克、镜头校正与高光恢复由 Apple 完成。版本按 9 → 8 → 7 → 6 依次尝试，只用文件支持的版本，某一版渲染失败就换下一版。

RAW 9 的资源按机型下载，最多等 8 秒，没准备好时本次先用旧版。**导出走同一条路径**，所以第一次处理某个机型时可能用旧版导出。

没有针对任何相机品牌或机型的专门处理。

<!-- 待补:canon 佳能专用处理的位置与触发条件 -->

## 缓存

| 缓存 | 上限 |
|---|---|
| RAW 解码结果 | 内存的 1/10，最多 3 GB |
| 缩略图（内存） | 内存的 1/16，最多 1 GB |
| 缩略图（磁盘） | 默认 5 GB |
| 胶片查找表 | 8 组 |

系统提示内存紧张时，内存缓存全部释放。

## 数据安全

- 数据库在启动时和运行中每小时检查一次，距上次备份满 20 小时才备份，保留 5 份。
- 每次打开都做完整性检查。换上备份之前，先复制一份并确认完好；原来的库改名保留。
- 永久删除时先把文件移到系统废纸篓，成功后才删记录。
- 编辑以 JSON 存在 `assets.edit`，没有格式版本号。读取时缺少的字段用默认值，所以新字段的默认值必须是「没有效果」。

## 添加功能

### 添加一个滑块

以「清晰度」为例，搜索 `clarity` 可以找到每一处：

1. `Core/Edit.swift`：加字段，默认值为没有效果
2. `CDFCore/include/ShaderTypes.h`：加着色器常量
3. `Imaging/RendererUniforms.swift`：赋值；如果依赖引导滤波底层，一并改 `usesGuide`
4. `Shaders/*.metal`：实现。用到更大的模糊半径时，要改 `Renderer.tileMargin`，否则导出会有接缝
5. `Editor/AdjustPanel.swift`：加滑块，并加入该分组的「已修改 / 复位」列表
6. `Core/SelfTest.swift`：把新字段加进「各编辑字段」检查

### 添加一种胶片

1. 在 spektrafilm 的 `data/profiles` 里加 profile，按[胶片引擎](FILM_ENGINE.md#重新生成数据)重新生成 `film.bin` 与 `golden.json`
2. 可选：在 `auto.rs` 里加推荐规则
3. 界面、自检与巡检会自动包含新胶片。更新文档里的数量，并遵守 CC BY-SA 4.0

### 添加一种导出格式

1. `Imaging/Exporter.swift`：在格式枚举里加一项，补标题、扩展名、是否有质量参数和编码
2. 可选：在 `Library/ExportSheet.swift` 加预设或专属选项
3. 巡检会遍历全部格式

<!-- 待补:relight 光源模型所在文件、在渲染流程中的位置 -->

## 着色器与 Xcode

SwiftPM 不编译 `.metal`，由 `scripts/build.sh` 编译成 `default.metallib` 放进应用包。**改了 `.metal` 或 Rust 代码都要重新运行脚本。**

可以在 Xcode 里打开 `app/Package.swift` 读代码和编译（先运行一次 `scripts/build.sh`）。直接 ⌘R 运行时没有应用包，会因为找不到 `default.metallib` 而退出，请用 `scripts/build.sh --run`。

<!-- 待补:tests 如果带入了 --xcode / --prepare 与 Xcode 测试目标, 更新这一节 -->
