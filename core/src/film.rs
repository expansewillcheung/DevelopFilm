//! 光谱胶片引擎。
//!
//! 由 spektrafilm (Andrea Volpato, GPLv3, https://github.com/andreavolpato/spektrafilm,
//! commit 3bb2c2d) 移植并重构: 原实现逐像素做 81 波段积分, 这里把光谱积分
//! 全部预计算成小表, 像素级工作只剩查表, 交给 Metal 实时执行:
//!
//! ```text
//! Rec.2020 线性 -> XYZ -> 色度图(192²)×亮度 -> 胶片三层曝光 -> [光晕]
//!   -> 密度曲线 + DIR 偶联剂 -> [颗粒] -> LUT1 (33³) -> 相纸曝光
//!   -> 相纸曲线 -> LUT2 (33³) -> XYZ -> Rec.2020 线性
//! ```
//! 相纸曝光/胶片曝光只是对数域加法, 拖动滑块不需要重建任何表。
use crate::color::*;
use crate::data::{BANDS, FilmData, Profile, half_to_f32};
use crate::{process, scan::{self, SCANNERS}};
use std::sync::{Arc, Mutex};

pub const MAP: usize = 192;
pub const LUT: usize = 33;
pub const CURVE: usize = 256;
const GRAIN_DMIN: f64 = 0.03;

/// 与 include/dfcore.h 的 DFFilmParams 一致。
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FilmParams {
    /// 洋红 / 黄滤色偏移 (CC)
    pub m_shift: f32,
    pub y_shift: f32,
    /// 相纸反差, 1 = 原厂
    pub paper_gamma: f32,
    /// DIR 偶联剂强度 (色彩分离/边缘效应), 1 = 原厂
    pub couplers: f32,
    /// 推冲 (+) / 减冲 (-) 档数
    pub push: f32,
    /// PRINT / SCAN / LIGHTBOX
    pub output: u32,
    /// `SCANNERS` 的序号
    pub scanner: u32,
}
/// 印到相纸上; 反转片直接观看
pub const PRINT: u32 = 0;
/// 扫描仪直接扫底片
pub const SCAN: u32 = 1;
/// 放在灯箱上看底片本身
pub const LIGHTBOX: u32 = 2;
impl Default for FilmParams {
    fn default() -> Self {
        Self { m_shift: 0.0, y_shift: 0.0, paper_gamma: 1.0, couplers: 1.0, push: 0.0, output: PRINT, scanner: 0 }
    }
}

pub struct FilmTables {
    pub rgb_to_xyz: [f32; 9],
    pub xyz_to_rgb: [f32; 9],
    /// MAP×MAP×4, 行 = tc.x, 列 = tc.y
    pub exposure_map: Arc<Vec<f32>>,
    pub log_e: [f32; 2],
    /// CURVE×4: 成片曲线 (用于估算偶联剂释放量)
    pub film_curve: Vec<f32>,
    /// CURVE×4: 去除偶联剂影响后的曲线
    pub film_curve0: Vec<f32>,
    /// 供体行 × 受体列
    pub couplers: [f32; 9],
    pub density_max: [f32; 3],
    pub positive: bool,
    /// CURVE×4: 1 µm 像素下的颗粒标准差; 实际值再除以像素边长 (µm)
    pub grain: Arc<Vec<f32>>,
    pub halation: [f32; 3],
    pub halation_sigma_um: f32,
    /// 有第二级曲线: 相纸, 或扫描负片时的反相
    pub has_paper: bool,
    /// 扫描仪光学模糊 σ (µm): 135, 120
    pub scan_sigma_um: [f32; 2],
    pub lut1: Arc<Vec<f32>>,
    pub paper_curve: Vec<f32>,
    pub paper_log_e: [f32; 2],
    pub paper_max: [f32; 3],
    /// LUT³×4: log10 XYZ。有相纸时输入相纸密度, 反转片时输入胶片密度
    pub lut2: Arc<Vec<f32>>,
    mid: MidGray,
}

struct MidGray {
    curves: Vec<f64>,
    log_e: Vec<f64>,
    dye: Vec<f64>,
    base: Vec<f64>,
    /// 滤色后光源 × 相纸感度, 或扫描仪响应
    print: Vec<f64>,
    /// 扫描仪校色矩阵, 每行之和为 1; 印相时为单位阵
    mix: M3,
}

impl MidGray {
    /// 给定染料密度, 透过底片的光按三通道权重积分
    fn integrate(&self, dens: [f64; 3], weight: &[f64]) -> [f64; 3] {
        let mut acc = [0f64; 3];
        for k in 0..BANDS {
            let t = 10f64.powf(-(self.base[k] + (0..3).map(|c| dens[c] * self.dye[k * 3 + c]).sum::<f64>()));
            for c in 0..3 { acc[c] += t * weight[k * 3 + c] }
        }
        acc
    }
}

/// 场景颜色 (Rec.2020 线性) → 三层感光量。m 为行主序 3×3
fn expose(m: &[f32], map: &[f32], rgb: [f64; 3]) -> [f64; 3] {
    let xyz: [f64; 3] = std::array::from_fn(|i| (0..3).map(|j| m[i * 3 + j] as f64 * rgb[j]).sum());
    let b: f64 = xyz.iter().sum();
    let (u, v) = tri2quad(xyz[0] / b.max(1e-10), xyz[1] / b.max(1e-10));
    let s = (MAP - 1) as f64;
    let (fi, fj) = (u * s, v * s);
    let (i, j) = ((fi as usize).min(MAP - 2), (fj as usize).min(MAP - 2));
    let (a, w) = (fi - i as f64, fj - j as f64);
    std::array::from_fn(|c| {
        let g = |i: usize, j: usize| map[(i * MAP + j) * 4 + c] as f64;
        b * ((g(i, j) * (1.0 - w) + g(i, j + 1) * w) * (1.0 - a) + (g(i + 1, j) * (1.0 - w) + g(i + 1, j + 1) * w) * a)
    })
}

fn f64s(v: Vec<f32>) -> Vec<f64> {
    v.into_iter().map(f64::from).collect()
}

pub(crate) fn interp(x: f64, xs: &[f64], ys: impl Fn(usize) -> f64) -> f64 {
    let n = xs.len();
    if x <= xs[0] {
        return ys(0);
    }
    if x >= xs[n - 1] {
        return ys(n - 1);
    }
    let i = xs.partition_point(|&v| v <= x).clamp(1, n - 1);
    let t = (x - xs[i - 1]) / (xs[i] - xs[i - 1]).max(1e-12);
    ys(i - 1) * (1.0 - t) + ys(i) * t
}

fn erf(x: f64) -> f64 {
    // W. J. Cody 的有理近似太长; 级数 + 连分式在双精度下足够
    let a = x.abs();
    let r = if a < 2.5 {
        let (mut sum, mut term) = (a, a);
        for n in 1..60 {
            term *= -a * a / n as f64;
            sum += term / (2 * n + 1) as f64;
        }
        sum * std::f64::consts::FRAC_2_SQRT_PI
    } else {
        let mut f = 0.0;
        for k in (1..60).rev() {
            f = k as f64 / 2.0 / (a + f);
        }
        1.0 - (-a * a).exp() / ((a + f) * std::f64::consts::PI.sqrt())
    };
    r.copysign(x)
}
fn cdf(z: f64) -> f64 {
    0.5 * (1.0 + erf(z / std::f64::consts::SQRT_2))
}

fn white(ill: &[f64], cmf: &[f64]) -> [f64; 3] {
    let y: f64 = (0..BANDS).map(|k| ill[k] * cmf[k * 3 + 1]).sum();
    std::array::from_fn(|c| (0..BANDS).map(|k| ill[k] * cmf[k * 3 + c]).sum::<f64>() / y)
}

pub fn tri2quad(x: f64, y: f64) -> (f64, f64) {
    (((1.0 - x) * (1.0 - x)).clamp(0.0, 1.0), (y / (1.0 - x).max(1e-10)).clamp(0.0, 1.0))
}

fn bilinear(map: &[f64], (u, v): (f64, f64)) -> [f64; 3] {
    let m = (MAP - 1) as f64;
    let (fi, fj) = (u * m, v * m);
    let (i, j) = ((fi as usize).min(MAP - 2), (fj as usize).min(MAP - 2));
    let (a, b) = (fi - i as f64, fj - j as f64);
    std::array::from_fn(|c| {
        let g = |i: usize, j: usize| map[(i * MAP + j) * 3 + c];
        (g(i, j) * (1.0 - b) + g(i, j + 1) * b) * (1.0 - a) + (g(i + 1, j) * (1.0 - b) + g(i + 1, j + 1) * b) * a
    })
}

/// 色度沿径向软压缩进可见光谱轨迹 (Reinhard knee, t=0 l=1 p=6)
fn compress_xy(x: f64, y: f64, w: (f64, f64), locus: &[f64]) -> (f64, f64) {
    let (dx, dy) = (x - w.0, y - w.1);
    let dist = dx.hypot(dy);
    if dist < 1e-9 {
        return (x, y);
    }
    let (dx, dy) = (dx / dist, dy / dist);
    let mut boundary = f64::INFINITY;
    for s in locus.windows(4).step_by(2) {
        let (ex, ey) = (s[2] - s[0], s[3] - s[1]);
        let den = dx * ey - dy * ex;
        if den.abs() <= 1e-12 {
            continue;
        }
        let (ox, oy) = (w.0 - s[0], w.1 - s[1]);
        let (t, u) = ((oy * ex - ox * ey) / den, (oy * dx - ox * dy) / den);
        if t > 1e-9 && (0.0..=1.0).contains(&u) {
            boundary = boundary.min(t);
        }
    }
    let n = dist / boundary.max(1e-12);
    let d = n / (1.0 + n.powi(6)).powf(1.0 / 6.0) * boundary;
    (w.0 + dx * d, w.1 + dy * d)
}

/// 每个滑块只影响一部分表, 其余的按输入缓存。容量用满时丢掉最久没用的。
struct Cache(Mutex<Vec<(String, Arc<Vec<f32>>)>>);
/// 只取决于胶片的表 (色度图 0.6 MB, 颗粒 4 KB): 装得下全部胶片, 否则依次预览时会轮流淘汰, 每次都要重算
static PER_FILM: Cache = Cache(Mutex::new(vec![]));
/// 光谱 LUT, 每张 0.6 MB
static LUTS: Cache = Cache(Mutex::new(vec![]));

impl Cache {
    fn get(&self, key: String, capacity: usize, build: impl FnOnce() -> Vec<f32>) -> Arc<Vec<f32>> {
        let find = |c: &mut Vec<(String, Arc<Vec<f32>>)>| {
            let e = c.iter().position(|e| e.0 == key).map(|i| c.remove(i))?;
            c.push(e.clone());
            Some(e.1)
        };
        if let Some(hit) = find(&mut self.0.lock().unwrap()) {
            return hit;
        }
        // 计算时不持锁, 其他线程可以同时取别的表
        let made = Arc::new(build());
        let mut c = self.0.lock().unwrap();
        if let Some(hit) = find(&mut c) {
            return hit;
        }
        if c.len() >= capacity {
            c.remove(0);
        }
        c.push((key, made.clone()));
        made
    }
}

fn exposure_map(d: &FilmData, film: &Profile, wxy: (f64, f64)) -> Arc<Vec<f32>> {
    PER_FILM.get(format!("map/{}", film.id), 64, || {
        let map = build_exposure_map(d, film, wxy);
        (0..MAP * MAP * 4).map(|i| if i % 4 == 3 { 1.0 } else { map[i / 4 * 3 + i % 4] as f32 }).collect()
    })
}

fn build_exposure_map(d: &FilmData, film: &Profile, wxy: (f64, f64)) -> Vec<f64> {
    let sens = f64s(d.need(&format!("{}.sens", film.id)));
    let ill = f64s(d.need(&format!("ill.{}", film.reference)));
    let win = f64s(d.need(&format!("{}.window", film.id)));
    let wl = f64s(d.need("wavelengths"));
    let window: Vec<f64> = wl
        .iter()
        .map(|&w| cdf((w - win[0]) / win[1]) * (1.0 - cdf((w - win[2]) / win[3])))
        .collect();
    let mut s = vec![0f32; BANDS * 3];
    for c in 0..3 {
        let (mut a, mut b) = (0.0, 0.0);
        for k in 0..BANDS {
            a += sens[k * 3 + c] * ill[k] * window[k];
            b += sens[k * 3 + c] * ill[k];
        }
        for k in 0..BANDS {
            s[k * 3 + c] = (sens[k * 3 + c] * window[k] * b / a) as f32;
        }
    }
    let spectra = d.half_bytes("spectra");
    let locus = f64s(d.need("locus"));
    let mut raw = vec![0f64; MAP * MAP * 3];
    par_rows(&mut raw, MAP * 3, |i, row| {
        let mut sp = [0f32; BANDS];
        for (px, src) in row.chunks_exact_mut(3).zip(spectra[i * MAP * BANDS * 2..].chunks_exact(BANDS * 2)) {
            for (v, b) in sp.iter_mut().zip(src.chunks_exact(2)) {
                *v = half_to_f32(u16::from_le_bytes([b[0], b[1]]));
            }
            let mut acc = [0f32; 3];
            for (v, s) in sp.iter().zip(s.chunks_exact(3)) {
                for c in 0..3 {
                    acc[c] += v * s[c];
                }
            }
            for c in 0..3 {
                px[c] = acc[c] as f64;
            }
        }
    });
    let m = (MAP - 1) as f64;
    let mut out = vec![0f64; MAP * MAP * 3];
    par_rows(&mut out, MAP * 3, |i, row| {
        for (j, px) in row.chunks_exact_mut(3).enumerate() {
            let (qx, qy) = (i as f64 / m, j as f64 / m);
            let r = qx.sqrt();
            let (x, y) = compress_xy(1.0 - r, qy * r, wxy, &locus);
            px.copy_from_slice(&bilinear(&raw, tri2quad(x, y)));
        }
    });
    out
}

/// 按行分给多个线程, 结果与逐行顺序计算完全相同。
fn par_rows<T: Send>(data: &mut [T], stride: usize, f: impl Fn(usize, &mut [T]) + Sync) {
    let threads = std::thread::available_parallelism().map_or(4, |n| n.get()).min(8);
    let rows = (data.len() / stride).div_ceil(threads);
    std::thread::scope(|s| {
        for (k, part) in data.chunks_mut(stride * rows).enumerate() {
            let f = &f;
            s.spawn(move || part.chunks_mut(stride).enumerate().for_each(|(i, row)| f(k * rows + i, row)));
        }
    });
}

/// 三染料层 -> 三通道积分。染料透过率可分离, 逐轴预计算后相乘,
/// 比逐节点求 10^x 快一个数量级。返回 log10。
fn spectral_lut(dye: &[f64], base: &[f64], lo: [f64; 3], hi: [f64; 3], weight: &[f64]) -> Vec<f32> {
    let axis: Vec<Vec<f32>> = (0..3)
        .map(|c| {
            let mut t = vec![0f32; LUT * BANDS];
            for i in 0..LUT {
                let den = lo[c] + (hi[c] - lo[c]) * i as f64 / (LUT - 1) as f64;
                for k in 0..BANDS {
                    t[i * BANDS + k] = 10f64.powf(-den * dye[k * 3 + c]) as f32;
                }
            }
            t
        })
        .collect();
    // 按波段打平为三段连续数组, 便于自动向量化
    let w: Vec<f32> = (0..3)
        .flat_map(|c| (0..BANDS).map(move |k| (c, k)))
        .map(|(c, k)| (weight[k * 3 + c] * 10f64.powf(-base[k])) as f32)
        .collect();
    let mut out = vec![0f32; LUT * LUT * LUT * 4];
    // z = 黄层 (B), y = 品红层 (G), x = 青层 (R), 与 Metal 3D 纹理布局一致
    par_rows(&mut out, LUT * LUT * 4, |z, plane| {
        let tz = &axis[2][z * BANDS..][..BANDS];
        for y in 0..LUT {
            let ty = &axis[1][y * BANDS..][..BANDS];
            let mut zyw = [[0f32; BANDS]; 3];
            for c in 0..3 {
                for k in 0..BANDS {
                    zyw[c][k] = tz[k] * ty[k] * w[c * BANDS + k];
                }
            }
            for x in 0..LUT {
                let tx = &axis[0][x * BANDS..][..BANDS];
                let px = &mut plane[(y * LUT + x) * 4..][..4];
                for c in 0..3 {
                    let mut lanes = [0f32; 9];
                    for (a, b) in tx.chunks_exact(9).zip(zyw[c].chunks_exact(9)) {
                        for l in 0..9 {
                            lanes[l] += a[l] * b[l];
                        }
                    }
                    px[c] = (lanes.iter().sum::<f32>() + 1e-10).log10();
                }
                px[3] = 1.0;
            }
        }
    });
    out
}

fn table4(n: usize, f: impl Fn(usize, usize) -> f64) -> Vec<f32> {
    (0..n * 4).map(|i| if i % 4 == 3 { 1.0 } else { f(i / 4, i % 4) as f32 }).collect()
}

/// spektrafilm 按片种给出的偶联剂矩阵 (供体行 × 受体列)
fn coupler_matrix(p: &Profile) -> [[f64; 3]; 3] {
    if !p.positive {
        return [[0.336, 0.353, 0.302], [0.154, 0.319, 0.353], [0.168, 0.226, 0.273]];
    }
    let k = match p.id.as_str() {
        "fujifilm_velvia_100" => 0.9,
        "fujifilm_provia_100f" => 1.3,
        _ => 1.0,
    };
    [[0.12, 0.12, 0.06], [0.08, 0.08, 0.06], [0.06, 0.06, 0.06]].map(|r: [f64; 3]| r.map(|v| v * k))
}

fn grain_table(film: &Profile, layers: &[f64], curves: &[f64], max: [f64; 3]) -> Vec<f32> {
    // 泊松-二项颗粒模型的解析方差: Var = Σ_层 Dmax·D·(1-p·u)/n, n ∝ 像素面积
    const AREA: f64 = 0.2;
    const SCALE: [f64; 3] = [1.6, 1.6, 3.2];
    const LAYER: [f64; 3] = [2.0, 1.0, 0.5];
    const UNIFORMITY: [f64; 3] = [0.97, 0.99, 0.97];
    let n = curves.len() / 3;
    let lay_max = |l: usize, c: usize| (0..n).map(|i| layers[(i * 3 + l) * 3 + c]).fold(0.0, f64::max);
    table4(CURVE, |i, c| {
        let dens = max[c] * i as f64 / (CURVE - 1) as f64;
        // 反转片曲线递减, 倒序后即可单调插值
        let idx = |i: usize| if film.positive { n - 1 - i } else { i };
        let xs: Vec<f64> = (0..n).map(|i| curves[idx(i) * 3 + c]).collect();
        let total: f64 = (0..3).map(|l| lay_max(l, c)).sum();
        (0..3)
            .map(|l| {
                let frac = lay_max(l, c) / total;
                let dmin = frac * GRAIN_DMIN;
                let v = interp(dens, &xs, |i| layers[(idx(i) * 3 + l) * 3 + c]) + dmin;
                let m = lay_max(l, c) + dmin;
                let p = (v / m).clamp(1e-6, 1.0 - 1e-6);
                let count = frac / (AREA * SCALE[c] * LAYER[l]);
                if count > 0.0 { m * v * (1.0 - p * UNIFORMITY[c]) / count } else { 0.0 }
            })
            .sum::<f64>()
            .max(0.0)
            .sqrt()
    })
}

impl FilmTables {
    /// 印相时负片必须给相纸, 反转片不用相纸。扫描与观片台忽略相纸。
    pub fn build(film: &str, paper: Option<&str>, prm: FilmParams) -> Option<FilmTables> {
        let d = FilmData::get();
        let film = d.profile(film).filter(|p| !p.paper)?;
        let scanner = (prm.output == SCAN).then(|| &SCANNERS[(prm.scanner as usize).min(SCANNERS.len() - 1)]);
        let [least, most] = process::range(film);
        let push = prm.push.clamp(least, most) as f64;
        let paper = match paper {
            _ if prm.output != PRINT => None,
            Some(id) if !film.positive => Some(d.profile(id).filter(|p| p.paper)?),
            None if !film.positive => return None,
            _ => None,
        };
        let cmf = f64s(d.need("cmfs"));
        let ref_white = white(&f64s(d.need(&format!("ill.{}", film.reference))), &cmf);
        let rgb_to_xyz = mul(&adapt(&CAT16, D65, ref_white), &REC2020_TO_XYZ);
        let sum: f64 = ref_white.iter().sum();
        let map = exposure_map(d, film, (ref_white[0] / sum, ref_white[1] / sum));

        let log_e = f64s(d.need(&format!("{}.logE", film.id)));
        let curves_raw = f64s(d.need(&format!("{}.curves", film.id)));
        let n = log_e.len();
        let min: [f64; 3] = std::array::from_fn(|c| (0..n).map(|i| curves_raw[i * 3 + c]).fold(f64::MAX, f64::min));
        let mut curves: Vec<f64> = curves_raw.iter().enumerate().map(|(i, v)| v - min[i % 3]).collect();
        let mut layers = f64s(d.need(&format!("{}.layers", film.id)));
        let normal = curves.clone();
        let mut mid_curves = curves_raw;
        if push != 0.0 {
            curves = process::develop(&log_e, &curves, 3, push, film.positive);
            layers = process::develop(&log_e, &layers, 9, push, film.positive);
            mid_curves = curves.clone();
        }
        let max: [f64; 3] = std::array::from_fn(|c| (0..n).map(|i| curves[i * 3 + c]).fold(0.0, f64::max));

        let coup = coupler_matrix(film).map(|r| r.map(|v| v * prm.couplers.clamp(0.0, 2.0) as f64));
        let silver = |i: usize, k: usize| if film.positive { max[k] - curves[i * 3 + k] } else { curves[i * 3 + k] };
        let shifted: [Vec<f64>; 3] = std::array::from_fn(|c| {
            let mut v: Vec<f64> = (0..n).map(|i| log_e[i] - (0..3).map(|k| silver(i, k) * coup[k][c]).sum::<f64>()).collect();
            // 偶联剂过强时位移后的坐标可能折返, 强制单调避免曲线撕裂
            for i in 1..n {
                v[i] = v[i].max(v[i - 1] + 1e-9);
            }
            v
        });
        let (e0, e1) = (log_e[0], log_e[n - 1]);
        let at = |i: usize| e0 + (e1 - e0) * i as f64 / (CURVE - 1) as f64;
        let film_curve = table4(CURVE, |i, c| interp(at(i), &log_e, |j| curves[j * 3 + c]));
        let film_curve0 = table4(CURVE, |i, c| interp(at(i), &shifted[c], |j| curves[j * 3 + c]));

        let dye = f64s(d.need(&format!("{}.dye", film.id)));
        let base = f64s(d.need(&format!("{}.base", film.id)));
        let mut mid = MidGray { curves: mid_curves, log_e: log_e.clone(), dye: dye.clone(), base: base.clone(), print: vec![], mix: scan::IDENTITY };
        let gray_e = expose(&rgb_to_xyz.map(|r| r.map(|v| v as f32)).concat(), &map, [0.184; 3]).map(|v| (v.max(0.0) + 1e-10).log10());
        let lo = [-GRAIN_DMIN; 3];
        let view = |p: &Profile| -> (Vec<f64>, [f64; 3]) {
            let ill = f64s(d.need(&format!("ill.{}", p.viewing)));
            let y: f64 = (0..BANDS).map(|k| ill[k] * cmf[k * 3 + 1]).sum();
            ((0..BANDS * 3).map(|i| ill[i / 3] * cmf[i] / y).collect(), white(&ill, &cmf))
        };

        let (mut lut1, mut paper_curve) = (Arc::new(vec![]), vec![0f32; CURVE * 4]);
        let (mut paper_log_e, mut paper_max) = ([0f32; 2], [0f32; 3]);
        let (lut2, view_white);
        if let Some(paper) = paper {
            let cc = d.neutral_filters(&paper.id, &film.id);
            let cc = [cc[0], cc[1] + prm.m_shift as f64, cc[2] + prm.y_shift as f64];
            let dich = f64s(d.need("dichroics"));
            let lamp = f64s(d.need("ill.TH-KG3"));
            let sens = f64s(d.need(&format!("{}.sens", paper.id)));
            mid.print = (0..BANDS * 3)
                .map(|i| {
                    let k = i / 3;
                    let f: f64 = (0..3).map(|c| 1.0 - (1.0 - dich[k * 3 + c]) * (1.0 - 10f64.powf(-cc[c] / 100.0))).product();
                    lamp[k] * f * sens[i]
                })
                .collect();
            if push != 0.0 {
                // 推冲改变了各层密度, 像冲印店那样重新配平滤色, 让中间灰保持原来的颜色
                let gray = |curves: &[f64]| mid.integrate(std::array::from_fn(|c| interp(gray_e[c], &mid.log_e, |i| curves[i * 3 + c])), &mid.print);
                let (was, now) = (gray(&normal), gray(&mid.curves));
                for (i, v) in mid.print.iter_mut().enumerate() { *v *= was[i % 3] / now[i % 3] }
            }
            // 键用取整前的浮点位, 任何改动都算新表
            let key = format!("print/{}/{:x}/{}/{:x}/{:x}", film.id, push.to_bits(), paper.id, prm.m_shift.to_bits(), prm.y_shift.to_bits());
            lut1 = LUTS.get(key, 12, || spectral_lut(&dye, &base, lo, max, &mid.print));

            let model = f64s(d.need(&format!("{}.model", paper.id)));
            let layers = model.len() / 9;
            let g = prm.paper_gamma.clamp(0.4, 2.5) as f64;
            let ple = f64s(d.need(&format!("{}.logE", paper.id)));
            let (p0, p1) = (ple[0], ple[ple.len() - 1]);
            paper_log_e = [p0 as f32, p1 as f32];
            let sum_layers = |x: f64, c: usize| -> f64 {
                (0..layers)
                    .map(|l| {
                        let v = |k: usize| model[(k * 3 + c) * layers + l];
                        let z = (x - v(0) / g) / if g == 1.0 { v(2) } else { (v(2) / g).max(0.05) };
                        v(1) * cdf(if paper.positive { -z } else { z })
                    })
                    .sum()
            };
            paper_curve = table4(CURVE, |i, c| sum_layers(p0 + (p1 - p0) * i as f64 / (CURVE - 1) as f64, c));
            let pmax: [f64; 3] = std::array::from_fn(|c| (0..CURVE).map(|i| paper_curve[i * 4 + c] as f64).fold(0.0, f64::max));
            paper_max = pmax.map(|v| v as f32);
            let (w, wh) = view(paper);
            lut2 = LUTS.get(format!("scan/{}/{:x}", paper.id, g.to_bits()), 12, || {
                spectral_lut(&f64s(d.need(&format!("{}.dye", paper.id))), &f64s(d.need(&format!("{}.base", paper.id))), [0.0; 3], pmax, &w)
            });
            view_white = wh;
        } else if let Some(s) = scanner.filter(|_| !film.positive) {
            // 扫描仪按中间灰逐通道平衡, 顺带去掉橙色片基
            let mut w = s.weights(&f64s(d.need("wavelengths")));
            let dens = couple(gray_e, &film_curve, &film_curve0, &coup.concat().iter().map(|v| *v as f32).collect::<Vec<_>>(), max.map(|v| v as f32), false, [e0 as f32, e1 as f32]);
            let through = mid.integrate(dens, &w);
            // 校色与放大机滤色同向, 单位同为 0.01 密度; 减去按亮度系数加权的平均, 只改颜色不改明暗
            let (m, y) = (prm.m_shift as f64, prm.y_shift as f64);
            let shift = [0.0, m, y].map(|v| v - (0.7152 * m + 0.0722 * y));
            for (i, v) in w.iter_mut().enumerate() { *v /= through[i % 3] }
            // 灰平衡经过偶联剂, 所以偶联剂也要进键
            let key = format!("digitize/{}/{:x}/{}/{:x}/{:x}/{:x}", film.id, push.to_bits(), s.id, prm.couplers.to_bits(), prm.m_shift.to_bits(), prm.y_shift.to_bits());
            lut1 = LUTS.get(key, 12, || {
                let mut lut = spectral_lut(&dye, &base, lo, max, &w);
                for px in lut.chunks_exact_mut(4) {
                    let v = apply(&s.mix, std::array::from_fn(|c| px[c] as f64));
                    for c in 0..3 { px[c] = (v[c] - shift[c] / 100.0) as f32 }
                }
                lut
            });
            (mid.print, mid.mix) = (w, s.mix);
            let g = prm.paper_gamma.clamp(0.4, 2.5) as f64;
            let (p0, p1) = (-3.5, 2.0);
            paper_log_e = [p0 as f32, p1 as f32];
            paper_curve = table4(CURVE, |i, _| s.tone(p0 + (p1 - p0) * i as f64 / (CURVE - 1) as f64, g));
            paper_max = [s.black as f32; 3];
            lut2 = LUTS.get(format!("encode/{:x}", s.black.to_bits()), 12, || scan::encode_lut(s.black));
            view_white = D65;
        } else {
            let (w, wh) = view(film);
            // 扫描反转片按色度目标校色, 结果与直接观看相同, 只是最深处受扫描仪动态范围限制
            let flare = scanner.filter(|s| s.range > 0.0).map_or(0.0, |s| 10f64.powf(-s.range));
            lut2 = LUTS.get(format!("view/{}/{:x}/{:x}", film.id, push.to_bits(), flare.to_bits()), 12, || {
                let mut lut = spectral_lut(&dye, &base, lo, max, &w);
                if flare > 0.0 {
                    for px in lut.chunks_exact_mut(4) {
                        for c in 0..3 { px[c] = (10f64.powf(px[c] as f64) + flare * wh[c]).log10() as f32 }
                    }
                }
                lut
            });
            view_white = wh;
        }
        let xyz_to_rgb = mul(&inverse(&REC2020_TO_XYZ), &adapt(&CAT02, view_white, D65));
        let still = film.usage == "still";
        let halation = match film.antihalation.as_str() {
            "strong" => [0.015, 0.005, 0.0],
            "weak" => [0.08, 0.02, 0.0],
            _ => [0.30, 0.10, 0.015],
        };
        let flat = |m: &M3| -> [f32; 9] { std::array::from_fn(|i| m[i / 3][i % 3] as f32) };
        Some(FilmTables {
            rgb_to_xyz: flat(&rgb_to_xyz),
            xyz_to_rgb: flat(&xyz_to_rgb),
            exposure_map: map,
            log_e: [e0 as f32, e1 as f32],
            film_curve,
            film_curve0,
            couplers: flat(&coup),
            density_max: max.map(|v| v as f32),
            positive: film.positive,
            grain: PER_FILM.get(format!("grain/{}/{:x}", film.id, push.to_bits()), 64, || grain_table(film, &layers, &curves, max)),
            halation,
            halation_sigma_um: if still { 65.0 } else { 50.0 },
            has_paper: !lut1.is_empty(),
            scan_sigma_um: scanner.map_or([0.0; 2], |s| s.sigma),
            lut1,
            paper_curve,
            paper_log_e,
            paper_max,
            lut2,
            mid,
        })
    }

    /// 相纸曝光归一化 (log10): 让 18% 灰在任何胶片曝光补偿下都印成同一亮度,
    /// 因此「胶片曝光」只改变肩部/趾部与颗粒质感, 不改变画面明暗。
    pub fn print_offset(&self, film_ev: f32) -> f32 {
        if !self.has_paper {
            return 0.0;
        }
        let m = &self.mid;
        let raw = self.expose([0.184; 3]);
        let mut dens = [0f64; 3];
        for c in 0..3 {
            let e = (raw[c].max(0.0) + 1e-10).log10() + film_ev as f64 * std::f64::consts::LOG10_2;
            dens[c] = interp(e, &m.log_e, |i| m.curves[i * 3 + c]);
        }
        let acc = m.integrate(dens, &m.print);
        -(apply(&m.mix, acc.map(|v| v.max(1e-10).log10())).iter().sum::<f64>() / 3.0) as f32
    }

    fn expose(&self, rgb: [f64; 3]) -> [f64; 3] { expose(&self.rgb_to_xyz, &self.exposure_map, rgb) }

    /// 印到相纸上或被扫描仪读到的三通道光量 (log10, 相对中间灰)
    pub fn scanned(&self, rgb: [f64; 3]) -> [f64; 3] {
        let (lo, cmy) = (-GRAIN_DMIN, self.develop(rgb, 0.0));
        trilinear(&self.lut1, std::array::from_fn(|c| (cmy[c] - lo) / (self.density_max[c] as f64 - lo)))
    }

    /// 显影后的三层染料密度
    fn develop(&self, rgb: [f64; 3], film_ev: f32) -> [f64; 3] {
        let raw = self.expose(rgb).map(|v| (v * 2f64.powf(film_ev as f64)).max(0.0) + 1e-10).map(f64::log10);
        couple(raw, &self.film_curve, &self.film_curve0, &self.couplers, self.density_max, self.positive, self.log_e)
    }

    /// CPU 参考实现, 与 Shaders/Film.metal 逐步对应 (无空间效应与颗粒)。
    pub fn eval(&self, rgb: [f64; 3], film_ev: f32, print_ev: f32) -> [f64; 3] {
        let mut cmy = self.develop(rgb, film_ev);
        let (mut lo, mut hi) = (-GRAIN_DMIN, self.density_max);
        if self.has_paper {
            let e = trilinear(&self.lut1, std::array::from_fn(|c| (cmy[c] - lo) / (hi[c] as f64 - lo)));
            let off = self.print_offset(film_ev) as f64 + print_ev as f64 * std::f64::consts::LOG10_2;
            cmy = std::array::from_fn(|c| curve(&self.paper_curve, c, e[c] + off, self.paper_log_e));
            (lo, hi) = (0.0, self.paper_max);
        }
        let xyz = trilinear(&self.lut2, std::array::from_fn(|c| (cmy[c] - lo) / (hi[c] as f64 - lo))).map(|v| 10f64.powf(v));
        std::array::from_fn(|i| (0..3).map(|j| self.xyz_to_rgb[i * 3 + j] as f64 * xyz[j]).sum())
    }
}

/// 密度曲线加偶联剂抑制 (不含扩散)。raw 为 log10 曝光
fn couple(raw: [f64; 3], film: &[f32], film0: &[f32], couplers: &[f32], max: [f32; 3], positive: bool, log_e: [f32; 2]) -> [f64; 3] {
    let d: [f64; 3] = std::array::from_fn(|c| curve(film, c, raw[c], log_e));
    let silver: [f64; 3] = std::array::from_fn(|c| if positive { max[c] as f64 - d[c] } else { d[c] });
    std::array::from_fn(|c| {
        let e = raw[c] - (0..3).map(|k| silver[k] * couplers[k * 3 + c] as f64).sum::<f64>();
        curve(film0, c, e, log_e)
    })
}

fn curve(t: &[f32], c: usize, x: f64, r: [f32; 2]) -> f64 {
    let f = ((x - r[0] as f64) / (r[1] - r[0]) as f64).clamp(0.0, 1.0) * (CURVE - 1) as f64;
    let i = (f as usize).min(CURVE - 2);
    let a = f - i as f64;
    t[i * 4 + c] as f64 * (1.0 - a) + t[i * 4 + 4 + c] as f64 * a
}

fn trilinear(lut: &[f32], p: [f64; 3]) -> [f64; 3] {
    let f = p.map(|v| v.clamp(0.0, 1.0) * (LUT - 1) as f64);
    let i = f.map(|v| (v as usize).min(LUT - 2));
    let mut out = [0.0; 3];
    for n in 0..8 {
        let o = [n & 1, n >> 1 & 1, n >> 2];
        let w: f64 = (0..3).map(|a| { let t = f[a] - i[a] as f64; if o[a] == 1 { t } else { 1.0 - t } }).product();
        let idx = (((i[2] + o[2]) * LUT + i[1] + o[1]) * LUT + i[0] + o[0]) * 4;
        for c in 0..3 {
            out[c] += w * lut[idx + c] as f64;
        }
    }
    out
}
