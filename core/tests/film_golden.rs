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
                let t = FilmTables::build(&f.id, p, FilmParams { couplers: c, paper_gamma: 1.4, m_shift: 30.0, y_shift: -30.0 }).unwrap();
                assert!(t.grain.iter().all(|v| v.is_finite()));
                for i in [[0.0; 3], [50.0; 3], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0]] {
                    assert!(t.eval(i, 3.0, -2.0).iter().all(|v| v.is_finite()), "{} {p:?}", f.id);
                }
            }
        }
    }
}
