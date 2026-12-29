# 第三方来源

DevelopFilm 以 GPL-3.0-only 发布, 见 LICENSE。

## spektrafilm — Andrea Volpato
https://github.com/andreavolpato/spektrafilm (commit 3bb2c2d2801ff68b92019cf1dbcbb133d60832bc)

- **代码 (GPLv3)**: `core/src/film.rs` 与 `app/Sources/DevelopFilm/Shaders/` 中的胶片部分由其 Python 实现移植。
  主要改动: 光谱积分预计算为 LUT; 颗粒由逐像素随机抽样改为等方差的解析模型; 光晕与偶联剂扩散用高斯近似指数尾;
  输出端不使用 CAM16-UCS 色域压缩。
- **胶片/相纸 profile (CC BY-SA 4.0)**: `core/data/film.bin` 由 `tools/build_film_data.py` 从其 JSON profile 转换,
  数值未改动, 只改了存储格式 (float32) 并合并了光谱表。该文件继续以 CC BY-SA 4.0 授权, 见 `core/data/SPEKTRAFILM_LICENSE.txt`。
- 光谱上采样表来自 hanatos (随 spektrafilm 分发); profile 的原始数据来自柯达、富士公开的数据表与文献。

胶片与相纸名称是各自权利人的商标, 仅用于说明所模拟的材料, 不代表获得其认可。

## 测试照片

`testdata/derived/` 内的小样片由 NASA 公有领域照片派生。其余测试照片不随仓库分发, 由脚本下载, 均为公有领域或 CC0,
逐张来源见 [docs/TEST_DATA.md](docs/TEST_DATA.md)。使用 NASA 照片不代表获得 NASA 认可。
