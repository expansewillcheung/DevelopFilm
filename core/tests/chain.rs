//! 冲洗、扫描与观片台。
use dfcore::{color::oklab, data::{FilmData, Profile}, film::*, process, scan::SCANNERS};

fn films() -> impl Iterator<Item = &'static Profile> {
    FilmData::get().profiles().iter().filter(|p| !p.paper)
}
fn build(f: &Profile, p: FilmParams) -> FilmTables {
    FilmTables::build(&f.id, (!f.positive).then(|| f.target_print.as_deref().unwrap_or("kodak_portra_endura")), p).unwrap()
}
fn chroma(v: [f64; 3]) -> f64 {
    let o = oklab(v);
    o[1].hypot(o[2])
}

/// 由 Portra 800 原冲曲线推算的推冲曲线, 要接近柯达公布的两组 (数据里的 push1 / push2)。
#[test]
fn push_model_matches_published_portra_800() {
    let base = build(films().find(|f| f.id == "kodak_portra_800").unwrap(), FilmParams::default());
    let at = |t: &FilmTables, c: usize, x: f64| {
        let f = (x - t.log_e[0] as f64) / (t.log_e[1] - t.log_e[0]) as f64 * (CURVE - 1) as f64;
        let (i, a) = (f as usize, f.fract());
        t.film_curve[i * 4 + c] as f64 * (1.0 - a) + t.film_curve[i * 4 + 4 + c] as f64 * a
    };
    for (n, id) in [(1.0, "kodak_portra_800_push1"), (2.0, "kodak_portra_800_push2")] {
        let ours = build(films().find(|f| f.id == "kodak_portra_800").unwrap(), FilmParams { push: n, ..Default::default() });
        let real = build(films().find(|f| f.id == id).unwrap(), FilmParams::default());
        for c in 0..3 {
            // 上游把每组曲线都平移到中间灰密度相同, 比较前先对齐
            let want = at(&real, c, 0.0);
            let (mut lo, mut hi) = (-1.0, 2.0);
            for _ in 0..40 {
                let m = (lo + hi) / 2.0;
                if at(&ours, c, m) < want { lo = m } else { hi = m }
            }
            let (mut sum, mut old, mut k) = (0.0, 0.0, 0.0);
            for i in -15..=15 {
                let x = i as f64 / 10.0;
                sum += (at(&ours, c, x + lo) - at(&real, c, x)).powi(2);
                old += (at(&base, c, x) - at(&real, c, x)).powi(2);
                k += 1.0;
            }
            let (rms, before) = ((sum / k as f64).sqrt(), (old / k as f64).sqrt());
            println!("{id} 通道 {c}: 均方差 {rms:.3} 密度 (不推冲为 {before:.3})");
            assert!(rms < 0.06 && rms < before * 0.5);
        }
    }
}

#[test]
fn push_keeps_the_gray_and_raises_contrast() {
    for f in films().filter(|f| process::range(f)[1] > 0.0) {
        let (n, p) = (build(f, FilmParams::default()), build(f, FilmParams { push: 1.0, ..Default::default() }));
        let l = |t: &FilmTables, v: f64| oklab(t.eval([v; 3], 0.0, 0.0));
        let (a, b) = (l(&n, 0.184), l(&p, 0.184));
        assert!((a[0] - b[0]).abs() < 0.03 && (a[1] - b[1]).abs() < 0.01 && (a[2] - b[2]).abs() < 0.01, "{} {a:?} {b:?}", f.id);
        assert!(l(&p, 0.4)[0] - l(&p, 0.08)[0] > l(&n, 0.4)[0] - l(&n, 0.08)[0], "{} 反差没有增加", f.id);
    }
    // 超出厂家范围的值按边界处理
    let k = films().find(|f| f.id == "kodak_kodachrome_64").unwrap();
    assert_eq!(build(k, FilmParams { push: 2.0, ..Default::default() }).eval([0.3, 0.2, 0.1], 0.0, 0.0), build(k, FilmParams::default()).eval([0.3, 0.2, 0.1], 0.0, 0.0));
}

#[test]
fn scans_are_neutral_positive_and_finite() {
    for f in films() {
        for scanner in 0..SCANNERS.len() as u32 {
            let t = build(f, FilmParams { output: SCAN, scanner, ..Default::default() });
            let gray = t.eval([0.184; 3], 0.0, 0.0);
            if !f.positive { assert!(chroma(gray) < 0.012 && (gray[1] - 0.184).abs() < 0.02, "{} {gray:?}", f.id) }
            let mut last = -1.0;
            for i in 0..24 {
                let v = t.eval([0.002 * 1.4f64.powi(i); 3], 0.0, 0.0);
                assert!(v.iter().all(|x| x.is_finite() && *x > -0.05 && *x < 1.1), "{} {v:?}", f.id);
                assert!(v[1] >= last - 1e-3, "{} 亮度次序颠倒", f.id);
                last = v[1];
            }
            // 胶片曝光变化时, 成片亮度由扫描曝光补回
            if !f.positive { assert!((t.eval([0.184; 3], 1.0, 0.0)[1] / gray[1] - 1.0).abs() < 0.15, "{}", f.id) }
        }
    }
}

#[test]
fn lightbox_shows_the_film_itself() {
    for f in films() {
        let t = build(f, FilmParams { output: LIGHTBOX, ..Default::default() });
        let (dark, bright) = (t.eval([0.02; 3], 0.0, 0.0), t.eval([0.9; 3], 0.0, 0.0));
        if f.positive {
            assert_eq!(bright, build(f, FilmParams::default()).eval([0.9; 3], 0.0, 0.0), "{}", f.id);
            assert!(bright[1] > dark[1]);
        } else {
            // 负片: 明暗相反, 片基偏橙
            assert!(dark[1] > bright[1] * 2.0, "{}", f.id);
            assert!(dark[0] > dark[2] * 1.2, "{} 没有橙色片基 {dark:?}", f.id);
        }
    }
}

/// 灰平衡与偶联剂有关: 换过偶联剂再换回来, 中间灰仍要是中性
#[test]
fn scan_gray_does_not_depend_on_history() {
    let f = films().find(|f| f.id == "fujifilm_c200").unwrap_or_else(|| films().find(|f| !f.positive).unwrap());
    for couplers in [2.0, 1.0, 0.0, 1.0] {
        let g = build(f, FilmParams { output: SCAN, couplers, ..Default::default() }).eval([0.184; 3], 0.0, 0.0);
        assert!(chroma(g) < 0.012, "偶联剂 {couplers}: {g:?}");
    }
}

/// 扫描校色只改颜色, 不改明暗
#[test]
fn scan_color_correction_keeps_brightness() {
    let f = films().find(|f| f.id == "kodak_portra_400").unwrap();
    let l = |m, y| oklab(build(f, FilmParams { output: SCAN, m_shift: m, y_shift: y, ..Default::default() }).eval([0.184; 3], 0.0, 0.0));
    let base = l(0.0, 0.0);
    for (m, y) in [(20.0, 0.0), (0.0, 20.0), (20.0, 20.0), (-20.0, -20.0)] {
        let v = l(m, y);
        println!("品红 {m} 黄 {y}: 亮度 {:+.3}, a {:+.3}, b {:+.3}", v[0] - base[0], v[1] - base[1], v[2] - base[2]);
        assert!((v[0] - base[0]).abs() < 0.04 && (v[1] - base[1]).hypot(v[2] - base[2]) > 0.01);
    }
}

/// 同一卷负片换着看, 查找表缓存不能互相串用
#[test]
fn outputs_do_not_share_cached_tables() {
    let f = films().find(|f| f.id == "kodak_portra_400").unwrap();
    let d = FilmParams::default();
    let looks = [d, FilmParams { push: 1.0, ..d }, FilmParams { output: SCAN, ..d }, FilmParams { output: SCAN, push: 1.0, ..d }, FilmParams { output: SCAN, m_shift: 10.0, ..d },
        FilmParams { output: SCAN, couplers: 2.0, ..d }, FilmParams { output: SCAN, scanner: 1, ..d }, FilmParams { output: LIGHTBOX, ..d }, FilmParams { output: LIGHTBOX, push: 1.0, ..d }];
    let round = || looks.map(|p| build(f, p).eval([0.4, 0.2, 0.1], 0.0, 0.0));
    let first = round();
    assert_eq!(first, round());
    for i in 0..looks.len() { for j in 0..i { assert_ne!(first[i], first[j], "{i} 与 {j}") } }
}
