//! 冲洗条件: 推冲与减冲。依据与推算范围见 docs/FILM_ENGINE.md「冲洗」。
//!
//! 推 n 档时, 测光也按高 n 档的感光度, 即少曝光 n 档, 再延长显影; 减冲相反。
//!
//! **负片**: 显影越久, 每一处的染料按同一比例增多, D' = G·D(曝光)。柯达只公布了 Portra 800 的推冲曲线,
//! 用这个式子由原冲曲线推算推一档、两档, 与公布曲线接近 (见 tests/chain.rs)。其他负片沿用同样的倍率, 属于推算。
//!
//! **反转片**: 富士说明 Provia 推冲后颜色与层次变化很小, 柯达说明 E100 推一档反差略增, 都没有给数值。
//! 所以少曝光的部分由首显全部补回, 反差每档加 5%, 这个 5% 是估计。
use crate::{data::Profile, film::interp};
use serde_json::{Value, json};

const REVERSAL_CONTRAST: f64 = 0.05;

/// 可选的推冲范围 (档)。反转片按厂家说明; 负片统一 -1...2
pub fn range(p: &Profile) -> [f32; 2] {
    match p.id.as_str() {
        _ if p.paper => [0.0, 0.0],
        // 本身就是推冲后的数据
        "kodak_portra_800_push1" | "kodak_portra_800_push2" => [0.0, 0.0],
        // 柯达 E-88: 不建议推冲
        "kodak_kodachrome_64" => [0.0, 0.0],
        "fujifilm_provia_100f" | "fujifilm_velvia_100" => [-0.5, 2.0],
        "kodak_ektachrome_100" => [0.0, 1.0],
        _ => [-1.0, 2.0],
    }
}

pub fn note(p: &Profile) -> &'static str {
    match p.id.as_str() {
        _ if range(p) == [0.0, 0.0] => "",
        "kodak_portra_800" => "C-41：原冲 3:15，推 1 档 3:45，推 2 档 4:15。推冲与柯达公布的曲线对照过，减冲为推算。",
        "fujifilm_provia_100f" => "E-6：富士标明可减 1/2 档到推 2 档，颜色与层次变化很小。",
        "fujifilm_velvia_100" => "E-6：富士标明可减 1/2 档到推 1 档，推 2 档视场景而定。",
        "kodak_ektachrome_100" => "E-6：首显原冲 6:00，推 1 档 8:00。柯达说明反差略增，幅度为估计。",
        _ if p.usage == "cine" => "ECN-2：减 1 档 2:30，原冲 3:00，推 1 档 3:40，推 2 档 4:40。效果按 Portra 800 推算。",
        _ => "C-41：原冲 3:15，推 1 档 3:45，推 2 档 4:15。厂家没有公布这款胶片的推冲效果，按 Portra 800 推算。",
    }
}

/// 胶片目录, 附上冲洗范围与说明
pub fn catalog(profiles: &[Profile]) -> Value {
    profiles.iter().map(|p| {
        let mut v = json!(p);
        (v["push_range"], v["push_note"]) = (json!(range(p)), json!(note(p)));
        v
    }).collect()
}

/// 负片的密度倍率。推一档、两档取自 Portra 800; 减冲没有曲线, 取推冲的倒数
/// (柯达 H-24 的偏差图里, 显影缩短与延长同样时间, 反差的增减幅度相近)。
fn gain(push: f64) -> f64 {
    const G1: f64 = 1.214;
    const G2: f64 = 1.336;
    // 过 (0, 1) (1, G1) (2, G2) 的二次曲线
    let up = |n: f64| 1.0 + n * (G1 - 1.0) + n * (n - 1.0) / 2.0 * (G2 - 2.0 * G1 + 1.0);
    if push >= 0.0 { up(push) } else { 1.0 / up(-push) }
}

/// 换算一组 [曝光][数值…] 曲线, `stride` 为每个曝光点的数值个数。曝光 0 为中间灰
pub fn develop(log_e: &[f64], curves: &[f64], stride: usize, push: f64, positive: bool) -> Vec<f64> {
    let (g, k, shift) = if positive { (1.0, 1.0 + REVERSAL_CONTRAST * push, 0.0) } else { (gain(push), 1.0, push * std::f64::consts::LOG10_2) };
    (0..curves.len()).map(|i| g * interp(log_e[i / stride] * k - shift, log_e, |j| curves[j * stride + i % stride])).collect()
}
