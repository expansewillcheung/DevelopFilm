//! 核心性能基准: cargo run --release --example bench
use dfcore::{auto, catalog::{Catalog, Filter}, film::*};
use serde_json::json;
use std::time::Instant;

fn time<T>(name: &str, n: u32, mut f: impl FnMut() -> T) {
    f(); // 预热
    let mut v: Vec<f64> = (0..n).map(|_| { let t = Instant::now(); std::hint::black_box(f()); t.elapsed().as_secs_f64() * 1e3 }).collect();
    v.sort_by(f64::total_cmp);
    println!("{name:<34} 中位 {:>8.2} ms   最差 {:>8.2} ms", v[v.len() / 2], v[v.len() - 1]);
}

fn main() {
    time("胶片全部表 (Portra 400 + Endura)", 20, || FilmTables::build("kodak_portra_400", Some("kodak_portra_endura"), FilmParams::default()));
    let t = FilmTables::build("kodak_portra_400", Some("kodak_portra_endura"), FilmParams::default()).unwrap();
    time("胶片/相纸曝光滑块 (print_offset)", 50, || t.print_offset(1.0));
    let px: Vec<f32> = (0..512 * 341 * 4).map(|i| (i as f32 * 0.7).sin().abs() * 0.5).collect();
    let ctx = auto::Context { faces: vec![[0.3, 0.2, 0.3, 0.4]], ..Default::default() };
    time("自动分析 512x341", 20, || auto::analyze(&auto::Image { px: &px, w: 512, h: 341 }, &ctx));

    let dir = std::env::temp_dir().join(format!("dfbench-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let c = Catalog::open(&dir.join("c.db")).unwrap();
    const N: usize = 100_000;
    let s = Instant::now();
    for k in 0..N / 5000 {
        let items: Vec<_> = (0..5000).map(|i| { let i = k * 5000 + i; json!({"path":format!("/Volumes/Photos/2026/{:03}/DSC{i:06}.ARW", i / 1000),"name":format!("DSC{i:06}.ARW"),"taken":(i * 7) as f64,"raw":true,"camera":"ILCE-7RM5","width":9504,"height":6336}) }).collect();
        c.call(&json!({"op":"import","items":items}).to_string()).unwrap();
    }
    println!("{:<34} {:>8.0} ms", "导入 10 万条记录", s.elapsed().as_secs_f64() * 1e3);
    let f = |s: &str, t: &str| Filter { scope: s.into(), text: t.into(), ..Default::default() };
    time("查询全部 (10 万张)", 10, || c.query(&f("all", "")).unwrap().len());
    time("文本搜索 (10 万张)", 10, || c.query(&f("all", "DSC0123")).unwrap().len());
    time("打标记 (单张)", 50, || c.call(r#"{"op":"mark","ids":[500],"flag":1}"#).unwrap());
    time("侧栏计数", 10, || c.call(r#"{"op":"counts"}"#).unwrap());
    let print = "AACAPwAAAAAAAIA/AAAAAA".repeat(48);
    let s = Instant::now();
    for id in 1..=2000 {
        c.call(&json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.7},"faces":[{"rect":[0.1,0.1,0.2,0.2],"quality":0.5,"embedding":print}],"tags":[["portrait",0.9]],"print":print}).to_string()).unwrap();
    }
    println!("{:<34} {:>8.2} ms", "写入分析结果 (每张)", s.elapsed().as_secs_f64() * 1e3 / 2000.0);
    time("连拍归组评判 (2000 张)", 5, || c.call(r#"{"op":"judge","strictness":0.5}"#).unwrap());
    time("人脸聚类 (2000 张脸)", 3, || c.call(r#"{"op":"cluster","threshold":0.8}"#).unwrap());
    std::fs::remove_dir_all(&dir).unwrap();
}
