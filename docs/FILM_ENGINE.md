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
2. **散射**：乳剂内的散射，高斯近似，σ 为 12 µm，分辨率不足以看出时跳过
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
- 颗粒由逐像素随机抽样改为等方差的解析模型
- 光晕与偶联剂扩散用高斯近似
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

模型与真实胶片冲印扫描件之间，也没有做过对比。

<!-- 待补:film-accel 复核结论、扩大后的对照范围与误差、优化前后的耗时 (注明机器与尺寸) -->

## 重新生成数据

`core/data/film.bin` 与对照数据 `core/tests/golden.json` 由脚本生成，需要 Python 3.13、numpy 和 spektrafilm 源码：

```bash
PYTHONPATH=<spektrafilm>/src python tools/build_film_data.py core/data core/tests
```

`film.bin` 是 spektrafilm profile 的转换件，**必须继续以 CC BY-SA 4.0 授权**。修改数值时要保留署名并注明改动。

增加胶片的步骤见[架构说明](ARCHITECTURE.md#添加一种胶片)。
