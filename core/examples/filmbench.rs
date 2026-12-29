//! 胶片查找表的重建耗时: cargo run --release --example filmbench
use dfcore::{data::FilmData, film::*};
use std::time::Instant;
fn time(name: &str, n: usize, mut f: impl FnMut(usize)) {
    let mut v: Vec<f64> = (0..n).map(|i| { let t = Instant::now(); f(i); t.elapsed().as_secs_f64() * 1e3 }).collect();
    v.sort_by(f64::total_cmp);
    println!("{name:<28} 中位 {:>7.2} ms   最快 {:>7.2} ms   最差 {:>7.2} ms", v[n / 2], v[0], v[n - 1]);
}
fn main() {
    let films: Vec<_> = FilmData::get().profiles().iter().filter(|p| !p.paper).cloned().collect();
    let build = |f: &str, positive: bool, p: FilmParams| { std::hint::black_box(FilmTables::build(f, if positive { None } else { Some("kodak_portra_endura") }, p).unwrap()); };
    for round in ["首次", "再次"] {
        let t = Instant::now();
        for f in &films { build(&f.id, f.positive, FilmParams::default()); }
        println!("{round}遍历 {} 种胶片: {:.1} ms", films.len(), t.elapsed().as_secs_f64() * 1e3);
    }
    let d = FilmParams::default();
    time("滤色滑块", 60, |i| build("kodak_portra_400", false, FilmParams { m_shift: i as f32 * 0.1, ..d }));
    time("相纸反差滑块", 60, |i| build("kodak_portra_400", false, FilmParams { paper_gamma: 1.0 + i as f32 * 0.005, ..d }));
    time("偶联剂滑块", 60, |i| build("kodak_portra_400", false, FilmParams { couplers: 1.0 + i as f32 * 0.01, ..d }));
}
