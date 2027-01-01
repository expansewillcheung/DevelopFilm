//! 与 spektrafilm 原版 Python 输出 (tools/build_film_data.py 生成) 对照。
use dfcore::film::*;
use serde_json::Value;

#[test]
fn matches_reference_implementation() {
    let g: Value = serde_json::from_str(include_str!("golden.json")).unwrap();
    let vec3 = |v: &Value| -> [f64; 3] { std::array::from_fn(|i| v[i].as_f64().unwrap()) };
    let (mut worst, mut sum, mut n) = (0f64, 0f64, 0);
    for case in g["cases"].as_array().unwrap() {
        let t = FilmTables::build(case["film"].as_str().unwrap(), case["paper"].as_str(), FilmParams::default()).unwrap();
        for (i, want) in g["input"].as_array().unwrap().iter().zip(case["rgb"].as_array().unwrap()) {
            let (got, want) = (t.eval(vec3(i), 0.0, 0.0), vec3(want));
            for c in 0..3 {
                // 在显示伽马下比较, 单位 = 8bit 码值
                let e = |v: f64| v.max(0.0).powf(1.0 / 2.2) * 255.0;
                let d = (e(got[c]) - e(want[c])).abs();
                if d > 1.0 { println!("{} {:?} in {i} got {got:?} want {want:?} Δ{d:.2}", case["film"], case["paper"]); }
                worst = worst.max(d); sum += d; n += 1;
            }
        }
    }
    println!("最大误差 {worst:.3}/255, 平均 {:.4}/255, {n} 个样本", sum / n as f64);
    assert!(worst < 2.0 && sum / (n as f64) < 0.25);
}

#[test]
fn film_ev_keeps_print_brightness() {
    let t = FilmTables::build("kodak_portra_400", Some("kodak_portra_endura"), FilmParams::default()).unwrap();
    let a = t.eval([0.184; 3], 0.0, 0.0)[1];
    let b = t.eval([0.184; 3], 2.0, 0.0)[1];
    assert!((a / b - 1.0).abs() < 0.12, "{a} {b}");
    // 相纸曝光越多越暗
    assert!(t.eval([0.184; 3], 0.0, 1.0)[1] < a);
}

#[test]
fn rejects_invalid_combinations() {
    assert!(FilmTables::build("kodak_portra_400", None, FilmParams::default()).is_none());
    assert!(FilmTables::build("nope", None, FilmParams::default()).is_none());
    assert!(FilmTables::build("kodak_2383", None, FilmParams::default()).is_none());
}

#[test]
fn every_pair_is_finite_at_extremes() {
    let d = dfcore::data::FilmData::get();
    let papers: Vec<_> = d.profiles().iter().filter(|p| p.paper).collect();
    for f in d.profiles().iter().filter(|p| !p.paper) {
        for p in if f.positive { vec![None] } else { papers.iter().map(|p| Some(p.id.as_str())).collect() } {
            for c in [0.0f32, 2.0] {
                let t = FilmTables::build(&f.id, p, FilmParams { couplers: c, paper_gamma: 1.4, m_shift: 30.0, y_shift: -30.0, ..Default::default() }).unwrap();
                assert!(t.grain.iter().all(|v| v.is_finite()));
                for i in [[0.0; 3], [50.0; 3], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0]] {
                    assert!(t.eval(i, 3.0, -2.0).iter().all(|v| v.is_finite()), "{} {p:?}", f.id);
                }
            }
        }
    }
}

/// 预览条会依次显影每一种胶片: 第二轮必须全部命中缓存, 且结果与首次计算相同。
#[test]
fn browsing_every_film_reuses_tables() {
    let films: Vec<_> = dfcore::data::FilmData::get().profiles().iter().filter(|p| !p.paper).collect();
    let round = || -> Vec<_> {
        films.iter().map(|f| FilmTables::build(&f.id, if f.positive { None } else { Some("kodak_portra_endura") }, FilmParams::default()).unwrap()).collect()
    };
    for ((a, b), f) in round().iter().zip(&round()).zip(&films) {
        assert!(std::sync::Arc::ptr_eq(&a.exposure_map, &b.exposure_map), "{} 的色度图被重算", f.id);
        assert_eq!(a.eval([0.4, 0.2, 0.1], 0.5, 0.2), b.eval([0.4, 0.2, 0.1], 0.5, 0.2));
    }
}

/// LUT 按输入缓存: 换过别的滤色、反差、相纸后再换回来, 结果必须和最初一样, 中间各不相同。
#[test]
fn cached_tables_follow_their_inputs() {
    let d = FilmParams::default();
    let looks = [("kodak_portra_endura", d), ("kodak_portra_endura", FilmParams { m_shift: 20.0, ..d }), ("kodak_portra_endura", FilmParams { y_shift: 20.0, ..d }),
        ("kodak_portra_endura", FilmParams { paper_gamma: 1.4, ..d }), ("kodak_portra_endura", FilmParams { couplers: 0.0, ..d }), ("kodak_supra_endura", d)];
    let round = || looks.map(|(p, prm)| FilmTables::build("kodak_portra_400", Some(p), prm).unwrap().eval([0.4, 0.2, 0.1], 0.0, 0.0));
    let first = round();
    assert_eq!(first, round());
    for i in 0..looks.len() {
        for j in 0..i { assert_ne!(first[i], first[j], "{i} 与 {j}"); }
    }
}
