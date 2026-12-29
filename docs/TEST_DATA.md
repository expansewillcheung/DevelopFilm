# 测试照片：来源与许可

全部测试照片都是公有领域或 CC0，没有「仅限非商用」的素材。

- 下载：`scripts/fetch-testdata.sh`，约 60 MB，放到 `build/testdata/`（不进 git）。每个文件都核对 sha256。
- 清单：[`testdata/photos.tsv`](../testdata/photos.tsv)，含下载地址、校验值、许可、作者、出处。
- 派生小样片：[`testdata/derived/`](../testdata/derived)，约 3 MB，随仓库入库，离线也能测。

## 下载的照片

| 文件 | 用途 | 许可 | 作者 | 出处 |
|---|---|---|---|---|
| `photos/portrait-1.jpg` | 人像: 平视半身, 选片/美颜/连拍的主样片 · 1536×1920 | 公有领域 (NASA) | ROBERT MARKOWITZ NASA-JSC | [出处](https://images.nasa.gov/details/jsc2025e058846_alt) |
| `photos/portrait-2.jpg` | 人像: 与 portrait-1 同一人, 穿宇航服, 测人物归类 · 1535×1920 | 公有领域 (NASA) | Helen Arase Vargas NASA-JSC | [出处](https://images.nasa.gov/details/jsc2025e073892_alt) |
| `photos/portrait-3.jpg` | 人像: 另一个人, 白色高光衣物 · 1535×1919 | 公有领域 (NASA) | Imagery Group | [出处](https://images.nasa.gov/details/jsc2025e081360_alt) |
| `photos/portrait-4.jpg` | 人像: 与 portrait-3 同一人, 全身小脸, 纯白背景 (过曝误判) · 1439×1920 | 公有领域 (NASA) | BILL STAFFORD NASA-JSC HOUSTON T | [出处](https://images.nasa.gov/details/jsc2026e034992_alt) |
| `photos/group.jpg` | 多张小脸拼图 (7 人) · 1920×1536 | 公有领域 (NASA) | NASA - Johnson Space Center | [出处](https://images.nasa.gov/details/iss074-s-002) |
| `photos/people-backs.jpg` | 室内多人背影: 有人无脸, 屏幕高光 · 1920×1281 | 公有领域 (NASA) | NASA/Ken Ulbrich | [出处](https://images.nasa.gov/details/AFRC2018-0222-27) |
| `photos/night-launch.jpg` | 夜景: 极大光比, 大面积死黑加溢出 · 3000×2084 | 公有领域 (NASA) | NASA | [出处](https://images.nasa.gov/details/KSC-08pd3721) |
| `photos/aurora.jpg` | 弱光夜空: 噪点与暗部红色 · 1280×1920 | 公有领域 (NASA) | NASA/Ben Smegelsky | [出处](https://images.nasa.gov/details/KSC-20251111-PH-JBS01_0013) |
| `photos/backlit.jpg` | 逆光日出: 太阳光晕, 低反差前景 · 1920×1280 | 公有领域 (NASA) | NASA/Ben Smegelsky | [出处](https://images.nasa.gov/details/KSC-20210315-PH-JBS01_0015) |
| `photos/sunset.jpg` | 晚霞剪影: 暖色, 白平衡不应洗掉气氛; 天空蒙版 · 1920×1280 | 公有领域 (NASA) | NASA/Ben Smegelsky | [出处](https://images.nasa.gov/details/KSC-20210111-PH-JBS01_0021) |
| `photos/beach-daylight.jpg` | 日光风景: 蓝天白沙绿植, 天空蒙版与胶片推荐 · 3000×1955 | 公有领域 (NASA) | NASA | [出处](https://images.nasa.gov/details/KSC-03pd2389) |
| `photos/flamingo.jpg` | 动物: 长焦虚化, 清晰度分区 · 1920×1280 | 公有领域 (NASA) | NASA/Kim Shiflett | [出处](https://images.nasa.gov/details/KSC-20240111-PH-KLS01_0087) |
| `photos/ice.jpg` | 低反差大面积白色: 过曝与锐度误判 · 2000×954 | 公有领域 (NASA) | NASA | [出处](https://images.nasa.gov/details/GSFC_20171208_Archive_e001867) |
| `photos/earth-limb.jpg` | 九成以上纯黑, 欠曝误判与色带 · 1920×1280 | 公有领域 (NASA) | NASA | [出处](https://images.nasa.gov/details/iss061e123824) |
| `photos/apollo-film.jpg` | 真实 70mm 反转片扫描: 与胶片模拟对比 · 1920×1920 | 公有领域 (NASA) | NASA | [出处](https://images.nasa.gov/details/as11-40-5927) |
| `stress/zinnia-21mp.jpg` | 21MP 高细节: 缩放到 100%、全尺寸导出 · 5616×3744 | 公有领域 (NASA) | NASA/Ben Smegelsky | [出处](https://images.nasa.gov/details/KSC-20181127-PH_JBS01_0069) |
| `stress/egret-30mp.jpg` | 30MP 白羽黑底: 高光层次 · 6720×4480 | 公有领域 (NASA) | NASA/Glenn Benson | [出处](https://images.nasa.gov/details/KSC-20190925-PH-GEB01_0013) |
| `stress/portrait-82mp.jpg` | 82MP: 内存与分块导出上限 · 7870×10494 | 公有领域 (NASA) | BILL STAFFORD NASA-JSC HOUSTON T | [出处](https://images.nasa.gov/details/jsc2026e034992_alt) |
| `photos/coffee.png` | 静物: 木纹与瓷器; PNG · 600×400 | CC0 | Rachel Michetti | [出处](https://raw.githubusercontent.com/scikit-image/scikit-image/v0.24.0/skimage/data/_fetchers.py) |
| `photos/cat.png` | 猫: 毛发细节; 主体蒙版 · 451×300 | CC0 | Stefan van der Walt | [出处](https://raw.githubusercontent.com/scikit-image/scikit-image/v0.24.0/skimage/data/_fetchers.py) |
| `photos/rocket.jpg` | 小尺寸 (640×427) 火箭发射 · 640×427 | 公有领域 | SpaceX | [出处](https://raw.githubusercontent.com/scikit-image/scikit-image/v0.24.0/skimage/data/_fetchers.py) |
| `photos/iss030e122639.NEF` | RAW: 尼康 D3S | 公有领域 (NASA) | NASA | [出处](https://eol.jsc.nasa.gov/SearchPhotos/photo.pl?mission=ISS030&roll=E&frame=122639) |
| `photos/iss042e297200.NEF` | RAW: 尼康 D4, 极光夜景 | 公有领域 (NASA) | NASA | [出处](https://eol.jsc.nasa.gov/SearchPhotos/photo.pl?mission=ISS042&roll=E&frame=297200) |

## 派生小样片

由 `tools/make_testdata.py` 从上面的公有领域照片生成，本项目以 CC0 放弃这些派生文件的权利。

| 文件 | 检查什么 |
|---|---|
| `burst-1.jpg` `burst-2-blur.jpg` `burst-3.jpg` | 三连拍，中间一张是糊的：归组、淘汰糊片、组内只留一张 |
| `over.jpg` `under.jpg` | 过曝与欠曝判断 |
| `iss030e122639.JPG` | 与同名 NEF 组成 RAW+JPEG 对 |
| `edge-orientation-6.jpg` | EXIF 方向；摆正后红块在左上角 |
| `edge-gray.jpg` `edge-cmyk.jpg` `edge-alpha.png` | 灰度、CMYK、透明通道 |
| `edge-1x1.png` `edge-panorama.jpg` | 极小图与 6000×120 超长图 |
| `edge-location.jpg` | 带 GPS、IPTC 地名和虚构的机身序列号，检查导出时是否泄露 |

`coffee-heic.heic` 由下载脚本在 Mac 上用系统自带的 `sips` 转出。

## 许可依据

- **NASA 照片**：NASA 的[媒体使用说明](https://www.nasa.gov/nasa-brand-center/images-and-media/)写明其内容一般不受美国版权保护，含第三方版权的会另行标注。所选照片的元数据里没有版权标注。使用时注明来源 NASA，不得暗示 NASA 认可本产品。
- **照片里的人**：肖像是 NASA 公开发布的宇航员官方照。版权之外还有肖像权：用于测试没有问题，但不要拿去做广告或应用商店截图。
- **两张 NEF**：由 [rawpy](https://github.com/letmaik/rawpy) 的测试目录分发，原始出处是 NASA 约翰逊航天中心的[地球摄影库](https://eol.jsc.nasa.gov/)。两张都在那里核对过编号与机型（尼康 D3S、D4）。
- **`coffee.png`、`cat.png`、`rocket.jpg`**：由 [scikit-image](https://github.com/scikit-image/scikit-image) 分发，其源码注释写明前两张为 CC0，火箭照由 SpaceX 放入公有领域。

## 已停用的旧样片

以前的 CI 用过下面这些，现已全部换掉：

| 文件 | 原因 |
|---|---|
| `RAW_CANON_5DMARK2_PREPROD.CR2` | rawsamples.ch 素材，CC BY-NC-SA 4.0，禁止商用 |
| `obama.jpg` 等（face_recognition 项目） | 查不到明确许可 |

代价是目前没有佳能、索尼、富士的 RAW 样片。[raw.pixls.us](https://raw.pixls.us/) 上有许多 CC0 的 RAW，但编写时的网络环境连不上。建议在家里各下载一两张，或直接用自己拍的 RAW 测试。

## 添加照片

1. 确认是公有领域或 CC0，并留下能核对的出处页面。
2. 在 `testdata/photos.tsv` 加一行，用制表符分隔。`shasum -a 256 文件` 得到校验值。
3. 重新运行 `scripts/fetch-testdata.sh`。`photos/` 里的照片会自动进入单元测试与界面巡检。

`photos/` 里只能有一对 RAW+JPEG，也不能放损坏文件，界面巡检按这个前提核对张数。
