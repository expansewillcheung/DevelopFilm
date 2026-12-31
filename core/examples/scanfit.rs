//! 求扫描仪校色矩阵: 让全部负片的扫描颜色在平均意义上接近各自默认相纸的印相颜色。
//! 只有一个矩阵, 所以各款胶片之间的差别仍然保留。改了 scan.rs 的光谱响应后重新运行:
//! cargo run --release --example scanfit
use dfcore::{color::*, data::FilmData, film::*, scan::*};

fn main() {
    let colors = [[0.115, 0.075, 0.05], [0.5, 0.35, 0.25], [0.15, 0.19, 0.31], [0.12, 0.15, 0.06], [0.24, 0.23, 0.42], [0.22, 0.4, 0.38], [0.5, 0.25, 0.06], [0.1, 0.12, 0.33],
        [0.38, 0.13, 0.12], [0.09, 0.05, 0.13], [0.36, 0.44, 0.1], [0.6, 0.4, 0.07], [0.05, 0.07, 0.25], [0.12, 0.27, 0.09], [0.28, 0.07, 0.05], [0.7, 0.6, 0.1], [0.38, 0.13, 0.26], [0.08, 0.2, 0.32],
        [0.8; 3], [0.36; 3], [0.09; 3], [0.03; 3], [0.08, 0.25, 0.06], [0.4, 0.06, 0.04], [0.05, 0.12, 0.45]];
    let films: Vec<_> = FilmData::get().profiles().iter().filter(|p| !p.paper && !p.positive && p.usage == "still").collect();
    for (n, s) in SCANNERS.iter().enumerate() {
        // 样本: 校色前的三通道透光量 (log10), 目标颜色
        let mut data = vec![];
        for f in &films {
            let print = FilmTables::build(&f.id, Some(f.target_print.as_deref().unwrap_or("kodak_portra_endura")), FilmParams::default()).unwrap();
            let scan = FilmTables::build(&f.id, None, FilmParams { output: SCAN, scanner: n as u32, ..Default::default() }).unwrap();
            let back = inverse(&s.mix);
            for c in colors { data.push((apply(&back, scan.scanned(c)), oklab(print.eval(c, 0.0, 0.0)))) }
        }
        let error = |p: &[f64; 6]| -> f64 {
            let m = matrix(p);
            let mut e = 0.0;
            for (x, want) in &data {
                let got = oklab(s.display(apply(&m, *x)));
                e += (got[1] - want[1]).powi(2) + (got[2] - want[2]).powi(2) + 0.25 * (got[0] - want[0]).powi(2);
            }
            (e / data.len() as f64).sqrt() + 0.002 * p.iter().map(|v| v * v).sum::<f64>()
        };
        let (mut p, mut step) = ([0.0; 6], 0.1);
        let (start, mut best) = (error(&p), error(&p));
        while step > 1e-4 {
            let mut moved = false;
            for i in 0..6 { for d in [step, -step] {
                let mut q = p;
                q[i] += d;
                let e = error(&q);
                if e < best { (p, best, moved) = (q, e, true) }
            } }
            if !moved { step /= 2.0 }
        }
        println!("{:<10} 误差 {start:.4} → {best:.4}  mix: {:.3?}", s.id, matrix(&p));
    }
}
fn matrix(p: &[f64; 6]) -> M3 {
    [[1.0 - p[0] - p[1], p[0], p[1]], [p[2], 1.0 - p[2] - p[3], p[3]], [p[4], p[5], 1.0 - p[4] - p[5]]]
}
