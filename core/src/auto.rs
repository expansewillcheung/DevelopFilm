//! 自动调整、曝光诊断、胶片推荐、自动美颜、追色。
//! 输入是一张小尺寸的线性 Rec.2020 RGBA 浮点图 (场景参照, 未做显示映射)。
use crate::color::oklab;
use serde::{Deserialize, Serialize};

pub struct Image<'a> {
    pub px: &'a [f32],
    pub w: usize,
    pub h: usize,
}

#[derive(Deserialize, Default, Clone)]
#[serde(default)]
pub struct Context {
    pub raw: bool,
    /// 归一化脸框 (左上原点)
    pub faces: Vec<[f32; 4]>,
    pub tags: Vec<String>,
    pub iso: f32,
}

#[derive(Serialize, Default, Debug)]
pub struct Tone {
    pub exposure: f32,
    pub contrast: f32,
    pub highlights: f32,
    pub shadows: f32,
    pub whites: f32,
    pub blacks: f32,
    pub temp: f32,
    pub tint: f32,
    pub vibrance: f32,
}

#[derive(Serialize, Debug)]
pub struct Diagnosis {
    pub ev: f32,
    pub clip_high: f32,
    pub clip_low: f32,
    /// 动态范围 (EV, 1%–99%)
    pub range: f32,
    pub notes: Vec<String>,
}

#[derive(Serialize, Debug)]
pub struct Pick {
    pub film: String,
    pub paper: Option<String>,
    pub film_ev: f32,
    pub score: f32,
    pub reason: String,
}

#[derive(Serialize, Default, Debug)]
pub struct Beauty {
    pub smooth: f32,
    pub even: f32,
    pub whiten: f32,
    pub slim: f32,
    pub eyes: f32,
    pub eye_bright: f32,
    pub teeth: f32,
    pub dark_circles: f32,
}

#[derive(Serialize)]
pub struct Report {
    pub tone: Tone,
    pub diagnosis: Diagnosis,
    pub films: Vec<Pick>,
    pub beauty: Option<Beauty>,
}

/// 与 Shaders/Develop.metal 的白平衡增益一致: ±100 对应的 log2 增益
pub const TEMP_GAIN: f32 = 0.6;
pub const TINT_GAIN: f32 = 0.4;

fn lum(p: &[f32]) -> f32 {
    0.2627 * p[0] + 0.6780 * p[1] + 0.0593 * p[2]
}
fn pct(sorted: &[f32], q: f32) -> f32 {
    sorted[((sorted.len() - 1) as f32 * q) as usize]
}

struct Stats {
    sorted: Vec<f32>,
    mean_log: f32,
    clip_high: f32,
    clip_low: f32,
    /// 估计的中性点 log2(b/r), log2(sqrt(rb)/g)
    cast: (f32, f32),
    chroma: f32,
    green: f32,
    blue: f32,
    warm: f32,
}

fn stats(im: &Image) -> Option<Stats> {
    let px = im.px.get(..im.w * im.h * 4)?;
    let n = im.w * im.h;
    if n < 16 {
        return None;
    }
    let mut ev = Vec::with_capacity(n);
    let (mut hi, mut lo) = (0usize, 0usize);
    let mut acc = [0f64; 3];
    let (mut chroma, mut green, mut blue, mut warm) = (0f32, 0f32, 0f32, 0f32);
    for p in px.chunks_exact(4) {
        let l = lum(p);
        ev.push((l.max(1e-5) / 0.184).log2());
        hi += (p[0].max(p[1]).max(p[2]) >= 0.98) as usize;
        lo += (l < 0.002) as usize;
        let c = oklab([p[0], p[1], p[2]].map(|v| v.max(0.0) as f64));
        let (a, b) = (c[1] as f32, c[2] as f32);
        let ch = a.hypot(b);
        chroma += ch;
        if ch > 0.04 {
            let h = b.atan2(a).to_degrees();
            green += (105.0..170.0).contains(&h) as u8 as f32;
            blue += !(-140.0..170.0).contains(&h) as u8 as f32 + (-140.0..-60.0).contains(&h) as u8 as f32;
            warm += (15.0..100.0).contains(&h) as u8 as f32;
        }
        // shades-of-gray: 只统计未裁切、低饱和的像素, 避免大面积纯色物体带偏
        let (mx, mn) = (p[0].max(p[1]).max(p[2]), p[0].min(p[1]).min(p[2]));
        if mx < 0.95 && mn > 0.004 && mx / mn < 2.6 {
            for c in 0..3 {
                acc[c] += (p[c] as f64).powi(6);
            }
        }
    }
    let mean_log = ev.iter().sum::<f32>() / n as f32;
    ev.sort_by(f32::total_cmp);
    let g = acc.map(|v| (v.max(1e-60)).log2() as f32 / 6.0);
    let known = acc[1] > 1e-12;
    let f = n as f32;
    Some(Stats {
        sorted: ev, mean_log, clip_high: hi as f32 / f, clip_low: lo as f32 / f,
        cast: if known { (g[2] - g[0], (g[0] + g[2]) / 2.0 - g[1]) } else { (0.0, 0.0) },
        chroma: chroma / f, green: green / f, blue: blue / f, warm: warm / f,
    })
}

fn face_ev(im: &Image, faces: &[[f32; 4]]) -> Option<f32> {
    let (mut s, mut n) = (0.0, 0.0);
    for f in faces {
        // 只取脸框中部, 排除头发和背景
        let r = |a: f32, s: f32, m: usize| (((a + s * 0.25) * m as f32).max(0.0) as usize, (((a + s * 0.75) * m as f32).max(0.0) as usize).min(m));
        let ((x0, x1), (y0, y1)) = (r(f[0], f[2], im.w), r(f[1], f[3], im.h));
        for y in y0..y1 {
            for x in x0..x1 {
                s += (lum(&im.px[(y * im.w + x) * 4..]).max(1e-5) / 0.184).log2();
                n += 1.0;
            }
        }
    }
    (n > 0.0).then_some(s / n)
}

fn tone(im: &Image, st: &Stats, c: &Context) -> Tone {
    let face = face_ev(im, &c.faces);
    // 有人脸时让肤色落在中灰 +0.7EV 附近, 否则让对数平均靠近中灰偏下 (保留低调气氛)
    let target = match face {
        Some(f) => 0.65 * (0.7 - f) + 0.35 * (-0.5 - st.mean_log),
        None => -0.5 - st.mean_log,
    };
    let p = |q| pct(&st.sorted, q);
    let headroom = if c.raw { 4.0 } else { 2.45 } - p(0.99);
    let exposure = (target * 0.75).clamp(-2.5, 2.5).min(headroom.max(0.0) + 0.3);
    let exposure = if exposure.abs() < 0.08 { 0.0 } else { (exposure * 20.0).round() / 20.0 };
    let (lo, hi) = (p(0.02) + exposure, p(0.98) + exposure);
    let range = p(0.99) - p(0.01);
    let r = |v: f32| v.round();
    Tone {
        exposure,
        contrast: r(((6.5 - range) * 6.0).clamp(-15.0, 25.0)),
        highlights: r((-(hi - 1.9) * 28.0).clamp(-70.0, 0.0)),
        shadows: r(((-4.4 - lo) * 10.0).clamp(0.0, 32.0)),
        whites: r(((1.9 - hi) * 14.0).clamp(0.0, 25.0)),
        blacks: r((-(lo + 4.0) * 10.0).clamp(-25.0, 0.0)),
        // 阴影只轻提: 深色衣物和夜景本来就该暗, 提多了会发灰, 叠胶片后颜色发艳
        // 只修正 60%: 完全去掉色偏会毁掉黄昏和室内的气氛
        temp: r((st.cast.0 / (2.0 * TEMP_GAIN) * 60.0).clamp(-45.0, 45.0)),
        tint: r((-st.cast.1 / TINT_GAIN * 60.0).clamp(-30.0, 30.0)),
        vibrance: r(((0.07 - st.chroma) * 350.0).clamp(0.0, 22.0)),
    }
}

fn diagnose(st: &Stats, t: &Tone) -> Diagnosis {
    let mut notes = vec![];
    if t.exposure > 0.4 { notes.push(format!("曝光不足约 {:.1} EV", t.exposure)) }
    if t.exposure < -0.4 { notes.push(format!("曝光过度约 {:.1} EV", -t.exposure)) }
    if st.clip_high > 0.01 { notes.push(format!("高光溢出 {:.0}%", st.clip_high * 100.0)) }
    if st.clip_low > 0.08 { notes.push(format!("暗部死黑 {:.0}%", st.clip_low * 100.0)) }
    if t.temp > 12.0 { notes.push("画面偏冷".into()) }
    if t.temp < -12.0 { notes.push("画面偏暖".into()) }
    if t.tint > 10.0 { notes.push("画面偏绿".into()) }
    if t.tint < -10.0 { notes.push("画面偏洋红".into()) }
    let range = pct(&st.sorted, 0.99) - pct(&st.sorted, 0.01);
    if range > 9.0 { notes.push("光比很大, 已压高光提暗部".into()) }
    if notes.is_empty() { notes.push("曝光与白平衡正常".into()) }
    Diagnosis { ev: st.mean_log, clip_high: st.clip_high, clip_low: st.clip_low, range, notes }
}

fn films(st: &Stats, c: &Context) -> Vec<Pick> {
    // 整个标签相等才算: 按包含匹配时 husky 会当成天空, watermelon 当成水面
    let tag = |w: &[&str]| c.tags.iter().any(|t| w.contains(&t.as_str())) as u8 as f32;
    let faces = !c.faces.is_empty() as u8 as f32;
    let range = pct(&st.sorted, 0.99) - pct(&st.sorted, 0.01);
    let wide = ((range - 6.0) / 4.0).clamp(0.0, 1.0);
    let flat = 1.0 - wide;
    let night = ((c.iso - 1200.0) / 3000.0).clamp(0.0, 1.0).max(tag(&["night_sky", "nightclub", "concert", "candle", "candlestick"]));
    let day = 1.0 - night;
    let tungsten = (-st.cast.0 * 1.2).clamp(0.0, 1.0);
    let nature = (st.green * 2.0 + st.blue * 1.5).min(1.0).max(tag(&["mountain", "beach", "ocean", "forest", "flower", "sunflower", "sky", "blue_sky", "night_sky", "water", "water_body", "waterfall", "waterways", "underwater"]));
    let warm = (st.warm * 1.5).min(1.0).max(tag(&["sunset_sunrise", "food", "seafood"]));
    let street = tag(&["street", "street_sign", "streetcar", "vehicle", "engine_vehicle", "building", "structure", "road", "road_other", "dirt_road"]);
    let low_ev = |v: f32| if faces > 0.0 { v } else { 0.0 };
    let q: Vec<(&str, Option<&str>, f32, f32, &str)> = vec![
        ("kodak_portra_400", Some("kodak_portra_endura"), low_ev(1.0), 0.45 + 0.45 * faces + 0.15 * wide - 0.1 * nature, "肤色柔和, 宽容度大"),
        ("kodak_portra_160", Some("kodak_portra_endura"), low_ev(0.7), 0.35 + 0.40 * faces * day + 0.15 * flat, "低反差细腻肤色, 适合日光人像"),
        ("fujifilm_pro_400h", Some("fujifilm_crystal_archive_typeii"), low_ev(1.0), 0.35 + 0.35 * faces + 0.2 * nature * faces, "清透偏青绿, 适合户外人像"),
        ("kodak_portra_800", Some("kodak_portra_endura"), low_ev(0.5), 0.2 + 0.3 * faces * night + 0.3 * night, "弱光人像, 颗粒自然"),
        ("kodak_ektar_100", Some("kodak_supra_endura"), 0.0, 0.3 + 0.45 * nature * day - 0.25 * faces, "高饱和细颗粒, 适合风光"),
        ("fujifilm_velvia_100", None, 0.0, 0.2 + 0.55 * nature * flat * day - 0.4 * faces, "浓郁反转片, 适合低光比风光"),
        ("fujifilm_provia_100f", None, 0.0, 0.3 + 0.25 * nature * flat + 0.15 * street, "中性准确的反转片"),
        ("kodak_ektachrome_100", None, 0.0, 0.25 + 0.2 * st.blue * 2.0 + 0.2 * flat * day, "通透冷调反转片"),
        ("kodak_kodachrome_64", None, 0.0, 0.25 + 0.3 * street * day + 0.2 * warm * flat, "经典红黄, 复古街头"),
        ("kodak_gold_200", Some("kodak_portra_endura"), 0.5, 0.3 + 0.35 * warm * day + 0.1 * faces, "暖黄怀旧, 适合夕阳与日常"),
        ("kodak_ultramax_400", Some("kodak_endura_premier"), 0.3, 0.3 + 0.25 * street + 0.1 * warm, "鲜明的消费卷质感"),
        ("fujifilm_xtra_400", Some("fujifilm_crystal_archive_typeii"), 0.3, 0.25 + 0.25 * street + 0.15 * st.green, "偏绿日系日常"),
        ("fujifilm_c200", Some("fujifilm_crystal_archive_typeii"), 0.5, 0.25 + 0.2 * nature * day + 0.1 * faces, "清淡日系日光"),
        ("kodak_vision3_500t", Some("kodak_2383"), 0.0, 0.2 + 0.55 * night + 0.25 * tungsten, "电影灯光片, 夜景与钨丝灯"),
        ("kodak_vision3_250d", Some("kodak_2383"), 0.0, 0.3 + 0.25 * wide * day + 0.15 * street, "电影日光片, 高光滚降平滑"),
    ];
    let mut v: Vec<Pick> = q.into_iter().map(|(f, p, ev, s, r)| Pick { film: f.into(), paper: p.map(Into::into), film_ev: ev, score: s.clamp(0.0, 1.0), reason: r.into() }).collect();
    v.sort_by(|a, b| b.score.total_cmp(&a.score));
    v.truncate(4);
    v
}

fn beauty(im: &Image, faces: &[[f32; 4]]) -> Option<Beauty> {
    let f = faces.iter().max_by(|a, b| (a[2] * a[3]).total_cmp(&(b[2] * b[3])))?;
    let (x0, y0) = ((f[0] + f[2] * 0.2) * im.w as f32, (f[1] + f[3] * 0.3) * im.h as f32);
    let (w, h) = (f[2] * 0.6 * im.w as f32, f[3] * 0.5 * im.h as f32);
    let (x0, y0) = (x0.max(0.0) as usize, y0.max(0.0) as usize);
    let (w, h) = ((w as usize).min(im.w.saturating_sub(x0)), (h as usize).min(im.h.saturating_sub(y0)));
    let smallness = f[2].max(f[3]);
    if w < 8 || h < 8 {
        // 脸太小: 看不出皮肤细节, 只做最轻的处理
        return Some(Beauty { smooth: 15.0, even: 15.0, eye_bright: 10.0, ..Default::default() });
    }
    // 中频起伏 = 局部均值相对邻域的对数偏差, 与中性灰磨皮处理的频段一致
    // 脸被画面边缘切掉时取样区可能很扁, 步长不能超过高度的一半
    let r = (w / 12).min((h - 1) / 2).max(1);
    let at = |x: usize, y: usize| (lum(&im.px[((y0 + y) * im.w + x0 + x) * 4..]).max(1e-4)).log2();
    let block = |cx: usize, cy: usize, r: usize| {
        let (mut s, mut n) = (0.0, 0.0);
        for y in cy.saturating_sub(r)..(cy + r + 1).min(h) {
            for x in cx.saturating_sub(r)..(cx + r + 1).min(w) {
                s += at(x, y);
                n += 1.0;
            }
        }
        s / n
    };
    let (mut rough, mut n, mut ev) = (vec![], 0.0, 0.0);
    for y in (r..h - r).step_by(r) {
        for x in (r..w - r).step_by(r) {
            let a = block(x, y, r / 2);
            rough.push((a - block(x, y, r * 2)).abs());
            ev += a;
            n += 1.0;
        }
    }
    if rough.is_empty() { return None }
    rough.sort_by(f32::total_cmp);
    let m = rough[rough.len() / 2]; // 中位数不受眼睛、鼻影影响
    let ev = ev / n - 0.184f32.log2();
    Some(Beauty {
        smooth: (15.0 + m * 300.0).clamp(15.0, 45.0).round(),
        even: (15.0 + m * 200.0).clamp(15.0, 38.0).round(),
        whiten: ((0.8 - ev) * 12.0).clamp(0.0, 18.0).round(),
        // 脸型改动保持克制, 小脸和合照几乎不动
        slim: (smallness * 40.0).clamp(0.0, 14.0).round(),
        eyes: (smallness * 26.0).clamp(0.0, 10.0).round(),
        eye_bright: 20.0,
        teeth: 20.0,
        dark_circles: 25.0,
    })
}

pub fn analyze(im: &Image, c: &Context) -> Option<Report> {
    let st = stats(im)?;
    let t = tone(im, &st, c);
    Some(Report { diagnosis: diagnose(&st, &t), films: films(&st, c), beauty: beauty(im, &c.faces), tone: t })
}

#[derive(Serialize, Debug)]
pub struct Match {
    pub exposure: f32,
    pub contrast: f32,
    pub temp: f32,
    pub tint: f32,
    pub saturation: f32,
    /// 阴影 / 高光分离色调 [a, b], OkLab
    pub shadow_tint: [f32; 2],
    pub highlight_tint: [f32; 2],
}

/// 追色: 让 `im` 的影调与色彩统计向 `reference` 靠拢。
pub fn match_look(im: &Image, reference: &Image) -> Option<Match> {
    let (a, b) = (stats(im)?, stats(reference)?);
    let spread = |s: &Stats| (pct(&s.sorted, 0.9) - pct(&s.sorted, 0.1)).max(0.5);
    let tint = |im: &Image, s: &Stats, lo: f32, hi: f32| {
        let (lo, hi) = (pct(&s.sorted, lo), pct(&s.sorted, hi));
        let (mut t, mut n) = ([0f32; 2], 0.0);
        for p in im.px.chunks_exact(4) {
            let e = (lum(p).max(1e-5) / 0.184).log2();
            if (lo..=hi).contains(&e) {
                let c = oklab([p[0], p[1], p[2]].map(|v| v.max(0.0) as f64));
                t[0] += c[1] as f32;
                t[1] += c[2] as f32;
                n += 1.0;
            }
        }
        t.map(|v| v / f32::max(n, 1.0))
    };
    let d = |lo, hi| {
        let (x, y) = (tint(im, &a, lo, hi), tint(reference, &b, lo, hi));
        [(y[0] - x[0]).clamp(-0.08, 0.08), (y[1] - x[1]).clamp(-0.08, 0.08)]
    };
    Some(Match {
        exposure: (pct(&b.sorted, 0.5) - pct(&a.sorted, 0.5)).clamp(-3.0, 3.0),
        contrast: ((spread(&b) / spread(&a)).log2() * 60.0).clamp(-60.0, 60.0),
        temp: ((a.cast.0 - b.cast.0) / (2.0 * TEMP_GAIN) * 100.0).clamp(-80.0, 80.0),
        tint: ((b.cast.1 - a.cast.1) / TINT_GAIN * 100.0).clamp(-60.0, 60.0),
        saturation: ((b.chroma.max(0.005) / a.chroma.max(0.005)).log2() * 60.0).clamp(-70.0, 50.0),
        shadow_tint: d(0.02, 0.3),
        highlight_tint: d(0.7, 0.98),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn img(f: impl Fn(usize, usize) -> [f32; 3]) -> Vec<f32> {
        (0..64 * 64).flat_map(|i| { let c = f(i % 64, i / 64); [c[0], c[1], c[2], 1.0] }).collect()
    }
    fn ramp(k: [f32; 3]) -> Vec<f32> {
        img(move |x, _| { let l = 0.184 * 2f32.powf(x as f32 / 64.0 * 6.0 - 3.5); [l * k[0], l * k[1], l * k[2]] })
    }
    fn run(px: &[f32], c: &Context) -> Report { analyze(&Image { px, w: 64, h: 64 }, c).unwrap() }

    #[test]
    fn neutral_scene_is_left_alone() {
        let r = run(&ramp([1.0; 3]), &Context::default());
        assert!(r.tone.exposure.abs() < 0.3 && r.tone.temp == 0.0 && r.tone.tint == 0.0, "{:?}", r.tone);
    }
    #[test]
    fn exposure_and_cast_go_the_right_way() {
        let dark = run(&ramp([0.1; 3]), &Context { raw: true, ..Default::default() });
        assert!(dark.tone.exposure > 1.0 && dark.diagnosis.notes[0].contains("不足"));
        // 应用与着色器相同的增益后, 色偏必须变小
        for k in [[1.5, 1.0, 0.7], [0.8, 1.0, 1.4], [0.9, 1.2, 0.9], [1.1, 0.9, 1.1]] {
            let t = run(&ramp(k), &Context::default()).tone;
            let g = [t.temp / 100.0 * TEMP_GAIN, -t.tint / 100.0 * TINT_GAIN, -t.temp / 100.0 * TEMP_GAIN].map(f32::exp2);
            let spread = |k: [f32; 3]| (k[0] / k[1]).log2().abs() + (k[2] / k[1]).log2().abs();
            let after = std::array::from_fn(|i| k[i] * g[i]);
            assert!(spread(after) < spread(k) * 0.75, "{k:?} -> {after:?} {t:?}");
        }
    }
    #[test]
    fn matching_moves_toward_reference() {
        let (a, b) = (ramp([1.0; 3]), ramp([1.3, 1.0, 0.7]));
        let m = match_look(&Image { px: &a, w: 64, h: 64 }, &Image { px: &b, w: 64, h: 64 }).unwrap();
        assert!(m.temp > 20.0, "{m:?}");
        let s = match_look(&Image { px: &a, w: 64, h: 64 }, &Image { px: &a, w: 64, h: 64 }).unwrap();
        assert!(s.exposure == 0.0 && s.temp == 0.0 && s.saturation == 0.0);
    }
    #[test]
    fn recommendations_follow_scene() {
        let px = ramp([1.0; 3]);
        let p = run(&px, &Context { faces: vec![[0.3, 0.3, 0.3, 0.3]], ..Default::default() });
        assert!(p.films[0].film.contains("portra"), "{:?}", p.films);
        let n = run(&px, &Context { iso: 6400.0, ..Default::default() });
        assert_eq!(n.films[0].film, "kodak_vision3_500t");
        let d = crate::data::FilmData::get();
        for f in p.films.iter().chain(&n.films) {
            assert!(crate::film::FilmTables::build(&f.film, f.paper.as_deref(), Default::default()).is_some());
        }
        assert!(d.profiles().len() == 28);
    }
    #[test]
    fn husky_is_not_sky() {
        let px = ramp([1.0; 3]);
        let score = |t: &str| run(&px, &Context { tags: vec![t.into()], ..Default::default() }).films.iter().map(|f| f.film.clone()).collect::<Vec<_>>();
        assert_eq!(score("husky"), score("dog"));
        assert_eq!(score("watermelon"), score("dog"));
        assert_ne!(score("sky"), score("dog"));
    }
    #[test]
    fn dark_clothes_stay_dark() {
        // 上半是正常场景, 下半是近黑的西装
        let r = run(&img(|x, y| if y < 40 { [0.05 + x as f32 / 128.0; 3] } else { [0.002, 0.003, 0.005] }), &Context::default());
        assert!(r.tone.shadows > 0.0 && r.tone.shadows <= 32.0, "{:?}", r.tone);
    }
    #[test]
    fn rough_skin_gets_more_smoothing() {
        let c = Context { faces: vec![[0.1, 0.1, 0.8, 0.8]], ..Default::default() };
        let flat = run(&img(|_, _| [0.3, 0.2, 0.15]), &c).beauty.unwrap();
        let rough = run(&img(|x, y| { let k = if (x / 4 + y / 4) % 2 == 0 { 1.15 } else { 0.87 }; [0.3 * k, 0.2 * k, 0.15 * k] }), &c).beauty.unwrap();
        assert!(rough.smooth > flat.smooth + 10.0, "{flat:?} {rough:?}");
    }
    #[test]
    fn face_cut_by_edge_terminates() {
        // 脸框下缘出画, 取样区又宽又矮: 过去这里会下溢, 发布版等同死循环
        let (w, h) = (512, 340);
        let px = vec![0.3f32; w * h * 4];
        let c = Context { faces: vec![[0.2, 0.92, 0.6, 0.18]], ..Default::default() };
        assert!(analyze(&Image { px: &px, w, h }, &c).unwrap().beauty.is_some());
    }
    #[test]
    fn degenerate_input() {
        assert!(analyze(&Image { px: &[], w: 0, h: 0 }, &Context::default()).is_none());
        assert!(analyze(&Image { px: &[0.0; 8], w: 100, h: 100 }, &Context::default()).is_none());
        run(&vec![0.0; 64 * 64 * 4], &Context { faces: vec![[-1.0, -1.0, 5.0, 5.0], [0.99, 0.99, 0.5, 0.5]], ..Default::default() });
    }
}
