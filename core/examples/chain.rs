//! 整条流程的数值速览: cargo run --release --example chain
use dfcore::{color::oklab, data::FilmData, film::*, scan::SCANNERS};
fn main() {
    let lab = |v: [f64; 3]| { let o = oklab(v); format!("L{:.2} C{:.3} h{:>4.0}", o[0], o[1].hypot(o[2]), o[2].atan2(o[1]).to_degrees()) };
    let patches = [("灰.02", [0.02; 3]), ("灰.18", [0.184; 3]), ("灰.9", [0.9; 3]), ("肤", [0.45, 0.3, 0.2]), ("红", [0.4, 0.06, 0.04]), ("绿", [0.08, 0.25, 0.06]), ("蓝", [0.05, 0.12, 0.45])];
    for f in FilmData::get().profiles().iter().filter(|p| !p.paper) {
        let paper = (!f.positive).then(|| f.target_print.as_deref().unwrap_or("kodak_portra_endura"));
        let mut rows = vec![("印相".to_string(), FilmParams::default()), ("推1".into(), FilmParams { push: 1.0, ..Default::default() }), ("灯箱".into(), FilmParams { output: LIGHTBOX, ..Default::default() })];
        for (i, s) in SCANNERS.iter().enumerate() { rows.push((s.id.into(), FilmParams { output: SCAN, scanner: i as u32, ..Default::default() })) }
        println!("\n{}", f.id);
        for (name, p) in rows {
            let t = FilmTables::build(&f.id, paper, p).unwrap();
            println!("  {name:<9}{}", patches.iter().map(|(n, c)| format!("{n} {}", lab(t.eval(*c, 0.0, 0.0)))).collect::<Vec<_>>().join("  "));
        }
    }
}
