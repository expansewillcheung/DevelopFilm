# 第三方来源

DevelopFilm 以 GPL-3.0-only 发布, 见 LICENSE。

## spektrafilm — Andrea Volpato
https://github.com/andreavolpato/spektrafilm (commit 3bb2c2d2801ff68b92019cf1dbcbb133d60832bc)

- **代码 (GPLv3)**: `core/src/film.rs` 与 `app/Sources/DevelopFilm/Shaders/` 中的胶片部分由其 Python 实现移植。
  主要改动: 光谱积分预计算为 LUT; 颗粒由逐像素随机抽样改为等方差的解析模型; 光晕与偶联剂扩散用高斯近似指数尾;
  输出端不使用 CAM16-UCS 色域压缩。
- **胶片/相纸 profile (CC BY-SA 4.0)**: `core/data/film.bin` 由 `tools/build_film_data.py` 从其 JSON profile 转换,
  并合并了光谱表。存储改为 float32 (光谱上采样表为 float16); 感光度由对数换算成线性; 缺失值 (NaN) 的感光度与染料密度记为 0,
  对应波长的片基密度记为 1000 (不透光); 其余数值未改动。该文件继续以 CC BY-SA 4.0 授权, 见 `core/data/SPEKTRAFILM_LICENSE.txt`; 改动记录见 `core/data/CHANGELOG.txt`。
- 光谱上采样表来自 hanatos (随 spektrafilm 分发); profile 的原始数据来自柯达、富士公开的数据表与文献。

## SOLBE — shibten
https://github.com/shibten/SOLBE (1.0.1, commit b31b507)

- **数值 (GPLv3)**: `core/src/scan.rs` 中 HS-1800、SP-3000、X5 与滚筒扫描的光谱响应、成片反差与最深密度,
  以及 SP-3000 的 120 采样间距, 取自其 `ScannerParams.swift` 的估计值。没有搬用代码。SOLBE 同样源自 spektrafilm。

胶片、相纸与扫描仪名称是各自权利人的商标, 仅用于说明所模拟的材料, 不代表获得其认可。
