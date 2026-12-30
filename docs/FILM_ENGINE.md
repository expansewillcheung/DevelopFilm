# 胶片引擎

模型移植自 [spektrafilm](https://github.com/andreavolpato/spektrafilm)（commit `3bb2c2d`）。它不用现成的 LUT 模仿颜色，而是模拟光线经过胶片、放大机、相纸到人眼的过程。许可见 [NOTICE](../NOTICE.md)。

## 分工

- **CPU（Rust，`core/src/film.rs`）**：换胶片、相纸或滤色时，把光谱积分预计算成查找表，最多用 8 个线程。同一文件里的 `eval` 是逐点计算的参考实现，只供测试对照。
- **GPU（Metal，`Shaders/Film.metal`）**：全部逐像素计算。改胶片曝光、相纸曝光、颗粒、光晕、画幅、强度时不需要重建表。

| 表 | 大小 | 内容 |
|---|---|---|
| 曝光色度图 | 192×192 | 场景颜色到三层感光量，含光谱上采样 |
| 曲线 | 256×4 | 密度曲线、去偶联剂曲线、颗粒标准差、相纸曲线 |
| LUT1、LUT2 | 各 33³ | 胶片密度到相纸曝光；相纸密度到观察颜色 |

光谱为 380–780 nm、间隔 5 nm，共 81 个波段。GPU 上的表为 16 位浮点。

## 计算流程

1. **曝光**：场景线性 Rec.2020 转到胶片的参考光源，查表得到三层感光量
2. **散射**：乳剂内的散射，每层两个高斯，宽窄与比例按各款胶片公布的 MTF 拟合。旧编辑仍用一个 12 µm 高斯
3. **光晕**：光线从片基反射造成的溢光，三个高斯叠加，静态片 σ 以 65 µm 为基准，电影卷 50 µm，按有无防光晕层取不同强度
4. **偶联剂**：显影时各层互相抑制，并向周围扩散，带来色彩分离与边缘对比
5. **显影与颗粒**：查密度曲线，再加上按密度计算幅度的噪声
6. **相纸**：滤色、曝光、相纸曲线。反转片跳过这一步
7. **观察**：按观察光源换算成颜色

第 2、3 步和偶联剂扩散、颗粒都按底片的物理尺寸换算，由「底片画幅」决定每像素多少微米。颗粒的空间尺度例外：它固定在输出像素上，画幅只改变幅度。

柔光镜在胶片之前，锐化、暗角、曲线、用户 LUT 在胶片之后。

## 胶片与相纸

**彩色负片**
- 富士：C200、Pro 400H、X-Tra 400
- 柯达：Ektar 100、Gold 200、Portra 160、Portra 400、Portra 800、Portra 800 (Push 1)、Portra 800 (Push 2)、Ultramax 400

**反转片**
- 富士：Provia 100F、Velvia 100
- 柯达：Ektachrome 100、Kodachrome 64

**电影卷**
- 柯达：Verita 200D、Vision3 50D、Vision3 200T、Vision3 250D、Vision3 500T

**相纸**
- 富士：Crystal Archive Type II
- 柯达：Ektacolor Edge、Endura Premier、Portra Endura、Supra Endura、Ultra Endura
- 电影拷贝片：Vision 2383、Vision Premier 2393

默认相纸：富士负片用 Crystal Archive，柯达静态负片用 Portra Endura，电影卷用 2383。没有黑白胶片。

「为这张照片推荐」是手写的打分规则，不是模型。Portra 800 的两种增感版本、Vision3 50D、Vision3 200T、Verita 200D 不参与推荐。

## 与上游的差异

- 光谱积分预计算为查找表
- 33³ 查找表用三线性插值，曝光色度图用双线性插值
- 颗粒由逐像素随机抽样改为解析方差加高斯噪声，强度 1 等于上游默认。0.7.0 build 8 及以前偏强 2.24 倍，旧编辑读取时会换算，外观不变
- 光晕与偶联剂扩散用高斯近似；偶联剂的长尾只用一个高斯
- 乳剂散射与颗粒强度按厂商数据逐款标定，不用上游的统一参数，见[与真实胶片比](#与真实胶片比)
- 没有相纸眩光、扫描锐化和自动曝光
- 输出端不使用 CAM16-UCS 色域压缩，改为在 Display P3 内向同亮度的灰收拢
- 增加了「胶片强度」和「印相反差」

## 验证到什么程度

| 对照 | 范围 | 判定 |
|---|---|---|
| Rust 对 spektrafilm（`cargo test`） | 20 种胶片配默认相纸，另加两组 2383，共 22 组，每组 12 色 | 最大误差 < 2/255，平均 < 0.25/255 |
| GPU 对 Rust（`--self-test`） | 20 种胶片配默认相纸，每种 125 色 | 最大误差 < 2/255，平均 < 0.4/255 |

最近一次记录的 Rust 对照结果是最大 0.35/255、平均 0.04/255，见[测试报告](../TEST_REPORT.md)。

**这些数字只说明默认参数下的逐点颜色与上游一致。** 以下部分还没有与上游对照：

- 颗粒、散射、光晕、偶联剂扩散的空间效果
- 非默认的滤色、反差、曝光
- 没有作为默认的 5 种相纸：Ektacolor Edge、Endura Premier、Supra Endura、Ultra Endura、Vision Premier 2393

## 与真实胶片比

build 10 起，每款胶片的锐度与颗粒按厂商数据表标定，数值在 `Core/FilmCalibration.swift`。颜色数据核对后没有改动。

| 项目 | 标定后 | 依据 |
|---|---|---|
| 锐度 | 在成片上量，16 款 30 与 50 线对/毫米处平均误差 5.6%，最大 20%（build 9 在 50 处约为公布值的 2.5 倍） | 数据表的 MTF 曲线，读图误差约 5–10% |
| 颗粒，反转片与富士负片 | 按公布的单一数值缩放：Velvia、Provia、E100 为 8，Kodachrome 64 为 10，三款富士负片为 4 | 48 µm 圆孔的 RMS 颗粒度 ×1000 |
| 颗粒，电影负片与 Verita | 三层分别缩放到公布曲线，取净密度 0.5、1.0、1.5 三处的平均，单独一处最多差 29% | 粒度曲线，读图误差约 10% |
| 颗粒，柯达照相负片 | **推算**：以 Portra 400 不变为基准，按 Print Grain Index 的差换算，22 个单位算一倍 | 柯达不公布这些胶片的 RMS，并说明两种指标不能直接换算 |
| 底片的颜色数据 | 接近：6 款的特性曲线换算成密度计读数后，均方差约 0.09 密度，负片反差平均差 6%；四款负片的片基与中灰光谱、E100 与 Velvia 的染料光谱基本重合 | 数据表曲线图。密度计响应用近似曲线 |
| 成片颜色、光晕 | 无法判断 | 没有找到真实胶片的色卡实测或光晕实测 |

没有厂商数据、用替代值的：

- Gold 200、UltraMax 400 没有公布 MTF，取 Portra 160、400、800 与 Ektar 100 的平均
- Portra 800 的两种增感版本没有单独的 MTF，以未增感的曲线为准
- 富士与 Kodachrome 只公布一条 MTF 曲线，三层用同一目标

散射标定时已计入光晕（强度 1）与偶联剂的边缘增强（强度 1），改动这两个滑块会偏离公布值。照片本身的镜头与传感器模糊会叠加在上面，所以成片比同一镜头直接拍胶片略柔。颗粒随密度的变化仍沿用上游，单一密度处可能有偏差。与冲印扫描件的直接对比还没有做过。

编辑里的 `emulsion` 记录用哪套标定：1 是 build 9 及以前，2 是厂商数据。旧编辑读取时记为 1，渲染结果与 build 9 逐位相同；重新选胶片或重置「滤色与质感」后换成 2。

来源：[Velvia 100](https://archive.org/download/manualsonline-id-8a2be063-a576-9414-fd21-a085127eed70/8a2be063-a576-9414-fd21-a085127eed70.pdf)、[Provia 100F](https://asset.fujifilm.com/www/jp/files/2025-09/4fc51a5c0951d8692af25e0792e464de/datasheet_provia100f_01.pdf)、[Ektachrome E100](https://cdn.shopify.com/s/files/1/0339/5113/files/e4000_ektachrome_100.pdf)、[Kodachrome 64](https://125px.com/docs/film/kodak/e88-2009_06.pdf)、[Portra 400](https://125px.com/docs/film/kodak/e4050_portra_400-2016.pdf)、[Vision3 50D](https://juneleung.github.io/filmdoc/Kodak/CrNeg/5203_ti2657.pdf)、[250D](https://www.kodak.com/content/products-brochures/Film/VISION3-250D-Technical-Data-EN.pdf)、[500T](https://juneleung.github.io/filmdoc/Kodak/CrNeg/5219-Vision3-500T-tech.pdf)、[200T](https://www.kodak.com/content/products-brochures/Film/VISION-200T-Technical-Data_ES.pdf)、[Verita 200D](https://www.kodak.com/content/pdfs/motion/KODAK-VERITA-200D-5206-7206-technical-information.pdf)、[Portra 160](https://www.kodakprofessional.com/sites/default/files/2025-07/e4051.pdf)、[Portra 800](https://cdn.shopify.com/s/files/1/0339/5113/files/e4040_portra_800.pdf)、[UltraMax 400](https://kodakprofessional.com/sites/default/files/wysiwyg/pro/resources/E7023_max_400.pdf)、[C200](https://asset.fujifilm.com/master/emea/files/2020-10/98c3d5087c253f51c132a5d46059f131/films_c200_datasheet_01.pdf)。500T 数据表的 R、B 标注与柯达其他胶片相反，按标反处理

### 速度

0.7.0 只重算受影响的步骤：颗粒、相纸曝光、滤色、反差与强度只重算最后一步，查找表按输入分别缓存。复用中间结果与清空缓存后重算逐位相同，自检会检查。

| M4 上实测，24MP 照片 | 0.6.0 | 0.7.0 |
|---|---:|---:|
| 换胶片到出图 | 25.7 ms | 19.6 ms |
| 拖动滑块（套胶片） | 62 帧/秒 | 66 帧/秒 |
| 渲染胶片（仅 GPU） | 17.0 ms | 15.9 ms |

build 9 又把散射的两步合并，改胶片曝光或光晕时 GPU 时间从 14.8 ms 降到 13.3 ms（2880×1920）。与合并前相比，99.9% 的像素差别不到 0.5/255，个别像素最大约 4/255。

build 10 按厂商数据标定散射后，同一操作为 13.7 ms，导出 24MP 约慢 5%（只算渲染，不含解码与编码）。

完整对照见[测试报告](../TEST_REPORT.md)。

## 重新生成数据

`core/data/film.bin` 与对照数据 `core/tests/golden.json` 由脚本生成，需要 Python 3.13、numpy 和 spektrafilm 源码：

```bash
PYTHONPATH=<spektrafilm>/src python tools/build_film_data.py core/data core/tests
```

`film.bin` 是 spektrafilm profile 的转换件，**必须继续以 CC BY-SA 4.0 授权**。修改数值时要保留署名并注明改动。

增加胶片的步骤见[架构说明](ARCHITECTURE.md#添加一种胶片)。
