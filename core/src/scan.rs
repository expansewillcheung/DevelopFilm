//! 扫描仪: 光源 × 感光元件的光谱响应 → 三通道密度 → 去色罩、校色、反相。依据见 docs/FILM_ENGINE.md「扫描」。
use crate::{color::{M3, REC2020_TO_XYZ, apply, inverse}, data::BANDS, film::LUT};
use serde::Serialize;

/// 三通道光谱响应 (光源 × 感光元件)
pub enum Response {
    /// ISO 5-3 Status M, 彩色负片密度计的标准响应
    StatusM,
    /// 高斯近似: 峰值与半高宽 (nm)
    Bands([(f64, f64); 3]),
}

#[derive(Serialize)]
pub struct Scanner {
    pub id: &'static str,
    pub name: &'static str,
    pub note: &'static str,
    #[serde(skip)]
    pub response: Response,
    /// 三通道密度的校色矩阵 (行 = 输出), 每行之和为 1, 灰色不受影响。由 examples/scanfit.rs 求得
    #[serde(skip)]
    pub mix: M3,
    /// 中间灰处的成片反差, 相对场景
    #[serde(skip)]
    pub gamma: f64,
    /// 成片最深处的密度
    #[serde(skip)]
    pub black: f64,
    /// 能读出的最大密度, 只影响反转片的深暗部; 0 = 不限
    #[serde(skip)]
    pub range: f64,
    /// 光学模糊 σ (底片上的 µm): 135, 120。取采样间距的一半
    #[serde(skip)]
    pub sigma: [f32; 2],
}

pub const IDENTITY: M3 = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]];

// 具体机型都没有公布光谱响应与影调曲线。这里的响应、反差、最深密度取自 SOLBE (GPLv3, 见 NOTICE.md) 的估计值;
// 采样间距与动态范围有厂家数据的用厂家数据。
pub static SCANNERS: &[Scanner] = &[
    Scanner { id: "standard", name: "标准扫描", note: "光谱响应用 ISO 5-3 Status M，底片反差用柯达 Cineon 的 0.6。不模仿具体机型。",
        response: Response::StatusM, mix: [[0.928, 0.100, -0.028], [0.166, 0.680, 0.154], [0.112, 0.113, 0.775]], gamma: 1.4, black: 2.3, range: 0.0, sigma: [0.0, 0.0] },
    Scanner { id: "hs1800", name: "Noritsu HS-1800（近似）", note: "分辨率按厂家规格，颜色与反差为估计：厂家没有公布。",
        response: Response::Bands([(645.0, 20.0), (540.0, 20.0), (450.0, 20.0)]), mix: [[0.940, 0.085, -0.025], [0.206, 0.620, 0.174], [0.147, 0.128, 0.725]], gamma: 1.4, black: 2.2, range: 3.6, sigma: [2.7, 5.8] },
    Scanner { id: "sp3000", name: "Fujifilm SP-3000（近似）", note: "颜色、反差与分辨率均为估计：厂家没有公布。反差较高。",
        response: Response::Bands([(645.0, 20.0), (540.0, 20.0), (450.0, 20.0)]), mix: [[0.904, 0.101, -0.005], [0.223, 0.596, 0.181], [0.172, 0.143, 0.685]], gamma: 1.55, black: 2.25, range: 3.6, sigma: [3.3, 7.7] },
    Scanner { id: "x5", name: "Hasselblad X5（近似）", note: "分辨率与动态范围按厂家规格，颜色与反差为估计：厂家没有公布。反差较平。",
        response: Response::Bands([(615.0, 70.0), (535.0, 65.0), (455.0, 60.0)]), mix: [[1.436, -0.308, -0.128], [0.071, 0.868, 0.061], [0.028, -0.012, 0.984]], gamma: 1.25, black: 2.35, range: 4.9, sigma: [1.6, 4.0] },
    Scanner { id: "drum", name: "滚筒扫描（近似）", note: "动态范围按 Tango 的厂家规格，颜色与反差为估计：厂家没有公布。反差最平。",
        response: Response::Bands([(625.0, 60.0), (535.0, 55.0), (455.0, 50.0)]), mix: [[1.296, -0.163, -0.133], [0.111, 0.802, 0.087], [0.028, 0.030, 0.942]], gamma: 1.2, black: 2.45, range: 4.2, sigma: [1.2, 1.2] },
];

/// ANSI/ISO 5-3-1995 表 4: 起始波长, 每 10 nm 的 log10 光谱乘积, 表外两侧每 nm 的斜率。R/G/B
const STATUS_M: [(f64, &[f64], f64, f64); 3] = [
    (620.0, &[2.109, 4.479, 5.000, 4.899, 4.578, 4.252, 3.875, 3.491, 3.099, 2.687, 2.269, 1.859, 1.449, 1.054, 0.654, 0.254], 0.260, -0.040),
    (470.0, &[1.152, 2.207, 3.156, 3.804, 4.272, 4.626, 4.872, 5.000, 4.995, 4.818, 4.458, 3.915, 3.172, 2.239, 1.070], 0.106, -0.120),
    (410.0, &[2.103, 4.111, 4.632, 4.871, 5.000, 4.955, 4.743, 4.343, 3.743, 2.990, 1.852], 0.250, -0.220),
];
fn status_m(nm: f64, c: usize) -> f64 {
    let (start, v, short, long) = STATUS_M[c];
    let x = (nm - start) / 10.0;
    let last = v.len() - 1;
    10f64.powf(if x <= 0.0 { v[0] + x * 10.0 * short } else if x >= last as f64 { v[last] + (x - last as f64) * 10.0 * long } else {
        let i = x as usize;
        v[i] + (v[i + 1] - v[i]) * x.fract()
    })
}

/// 反相时假定的底片反差 (柯达 Cineon 约定)。各款胶片实际反差的差别因此会留在成片里
const NEGATIVE_GAMMA: f64 = 0.6;

const SRGB_TO_XYZ: M3 = [[0.4123908, 0.3575843, 0.1804808], [0.2126390, 0.7151687, 0.0721923], [0.0193308, 0.1191948, 0.9505322]];

/// 成片三通道密度 (sRGB 原色) → log10 XYZ, 布局与光谱 LUT 相同
pub fn encode_lut(black: f64) -> Vec<f32> {
    let level = |i: usize| 10f64.powf(-black * i as f64 / (LUT - 1) as f64);
    (0..LUT * LUT * LUT).flat_map(|n| {
        let v = apply(&SRGB_TO_XYZ, [level(n % LUT), level(n / LUT % LUT), level(n / LUT / LUT)]).map(|v| v.log10() as f32);
        [v[0], v[1], v[2], 1.0]
    }).collect()
}

impl Scanner {
    /// 81 波段 × 3 的权重, 每通道总和为 1
    pub fn weights(&self, wl: &[f64]) -> Vec<f64> {
        let raw = |k: usize, c: usize| match &self.response {
            Response::StatusM => status_m(wl[k], c),
            Response::Bands(b) => (-0.5 * ((wl[k] - b[c].0) / (b[c].1 / 2.3548)).powi(2)).exp(),
        };
        let sum: [f64; 3] = std::array::from_fn(|c| (0..BANDS).map(|k| raw(k, c)).sum());
        (0..BANDS * 3).map(|i| raw(i / 3, i % 3) / sum[i % 3]).collect()
    }
    /// 相对中间灰的三通道透光量 → 成片颜色 (Rec.2020 线性)
    pub fn display(&self, x: [f64; 3]) -> [f64; 3] {
        apply(&inverse(&REC2020_TO_XYZ), apply(&SRGB_TO_XYZ, x.map(|v| 10f64.powf(-self.tone(v, 1.0)))))
    }
    /// 反相后的成片密度。x = 相对中间灰的透光量 (log10), 底片越透光, 成片越深。
    /// 逻辑斯谛曲线: 中间灰仍为 18%, 斜率按底片的标准反差折算成 `gamma`。
    pub fn tone(&self, x: f64, contrast: f64) -> f64 {
        const MID: f64 = 0.735_182; // -log10(0.184)
        let k = self.gamma * contrast / NEGATIVE_GAMMA / (MID * (1.0 - MID / self.black));
        self.black / (1.0 + (self.black / MID - 1.0) * (-k * x).exp())
    }
}
