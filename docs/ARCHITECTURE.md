# 架构说明

给要改代码的人看。使用方法见 [README](../README.md)，测试见 [TESTING.md](TESTING.md)。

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

**为什么分两种语言**：与平台无关、需要数值对照的部分用 Rust，可以在 Linux 上测试；界面与苹果框架（Core Image RAW、Vision、Metal）用 Swift。

## Rust 核心 `core/src`

| 文件 | 职责 |
|---|---|
| `catalog.rs` | SQLite 图库。读写连接分离，后台写入不挡界面。网格查询返回定长 `Cell`，不经过 JSON |
| `film.rs` `data.rs` `color.rs` | 光谱胶片引擎。运行时把光谱积分预计算成查找表交给 GPU；`df_film_eval` 是自检用的 CPU 参考 |
| `cull.rs` | 评分、连拍归组、人脸聚类 |
| `auto.rs` | 自动影调、曝光诊断、胶片推荐、自动美颜、追色 |
| `lut.rs` `cache.rs` | `.cube` 解析与曲线插值；缩略图缓存清理 |
| `ffi.rs` | C 接口。每个入口都捕获 panic，核心出错时返回空值 |

图库操作走一个 JSON 入口 `df_catalog_call({"op": …})`。新增操作时，在 `catalog.rs` 的 `Op` 加一项并处理，再在 `Catalog.swift` 加一个方法。

**C 结构体要三处一致**：`ffi.rs`、`dfcore.h` 以及使用处。改完必须跑自检。

### 数据表

| 表 | 内容 |
|---|---|
| `assets` | 照片路径、拍摄信息、评分标记、编辑 JSON、分析结果 |
| `prints` | 整张照片的特征向量，用于连拍归组 |
| `faces` `people` | 人脸与人物姓名 |
| `tags` `albums` `album_assets` `meta` | 主题标签、相册、计数器 |

旧图库按 `PRAGMA user_version` 逐级升级。改表结构时加一级，不要改已有的级别。

## 渲染流程

`Renderer.encode` 按顺序执行，每一步都有缓存，只重算受影响的部分：

1. **几何**：裁剪、旋转、去瑕疵、液化、脸型
2. **引导滤波底层**：供高光、阴影、清晰度等使用
3. **皮肤频段**：磨皮、匀肤
4. **显影**：全部影调与颜色，在线性 Rec.2020 场景光中进行
5. **柔光镜**：放在胶片之前，与真实拍摄一致
6. **胶片**：曝光 → 散射与光晕 → 偶联剂 → 显影与颗粒 → 相纸
7. **输出**：显示映射、曲线、LUT、锐化、暗角

预览、缩略图和导出共用这条路径。导出分块渲染（`renderFull`），块边缘留够余量，接缝由自检核对。

**添加一个编辑参数**：
1. `Edit.swift` 加字段，默认值必须是「没有效果」。旧编辑缺少该字段时会用默认值。
2. `RendererUniforms.swift` 换算成着色器常量，`Common.h` 加对应字段。
3. 在 `.metal` 里使用，在面板里加滑块。
4. `SelfTest.swift` 会检查各编辑字段是否产生变化，把新字段加进去。

## 状态与保存

- **编辑不改原文件**，只以 JSON 存进数据库。换照片时会新建 `EditSession`，编辑不会串到别的照片。
- **撤销有两套**：编辑模式中的撤销归 `EditSession`；网格与单张查看时的撤销归 `LibraryStore`。查看时触发的自动调整、粘贴、还原由 `EditSession.perform` 登记到后者。
- **图库界面先更新内存再写库**，因此连续按键不用等数据库。
- **退出**时等待未完成的保存。

## 数据安全

- 数据库每天自动备份，保留 5 份。恢复前先把备份复制出来并确认能打开，才替换现有图库，旧图库改名保留。
- 永久删除时先把文件移到废纸篓，成功后才删记录。
- 环境变量 `DEVELOPFILM_HOME` 把图库、缓存、LUT、模型全部换到指定文件夹。单元测试在没有设置它时使用临时文件夹，不会碰真实图库。

## 着色器

SwiftPM 命令行不编译 `.metal`，由 `scripts/build.sh` 编译到 `build/shaders/default.metallib` 再放进 App 包。从 Xcode 直接运行时没有 App 包，调试版会改从 `build/shaders/` 加载。**所以改了 `.metal` 或 Rust 代码，都要重新运行 `scripts/build.sh --prepare`。**
