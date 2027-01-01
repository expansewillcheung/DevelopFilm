//! 选片: 评分、连拍归组、人脸聚类。输入来自 Vision / Core ML / Metal 的逐张分析。
use serde::{Deserialize, Serialize};

pub mod issue {
    pub const BLUR: u32 = 1;
    pub const EYES_CLOSED: u32 = 2;
    pub const LOOKING_AWAY: u32 = 4;
    pub const OVEREXPOSED: u32 = 8;
    pub const UNDEREXPOSED: u32 = 16;
    pub const SMUDGE: u32 = 32;
    pub const UTILITY: u32 = 64;
    pub const DUPLICATE: u32 = 128;
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct FaceInfo {
    /// 归一化矩形, 左上原点
    pub rect: [f32; 4],
    pub quality: f32,
    pub eyes_open: f32,
    pub gaze: f32,
    pub sharp: f32,
    /// base64 的 f32 特征向量
    pub embedding: String,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Metrics {
    /// 0..1, 主体区域清晰度
    pub sharp: f32,
    /// 画面里没有足够的细节, 量不出是否合焦 (雾、晴空、纯色); 此时 sharp 无意义
    pub featureless: bool,
    /// -1..1, Vision 美学分
    pub aesthetic: f32,
    pub utility: bool,
    pub smudge: f32,
    pub clip_high: f32,
    pub clip_low: f32,
    /// 平均亮度相对 18% 灰, EV
    pub ev: f32,
}

/// 合照里只关心足够大的脸, 背景路人闭眼不应毁掉一张好片。
pub(crate) fn main_faces(faces: &[FaceInfo]) -> impl Iterator<Item = &FaceInfo> {
    let max = faces.iter().map(|f| f.rect[2] * f.rect[3]).fold(0.0, f32::max);
    faces.iter().filter(move |f| f.rect[2] * f.rect[3] >= max * 0.3)
}

pub fn evaluate(m: &Metrics, faces: &[FaceInfo]) -> (f32, u32) {
    let mut bits = 0;
    let main: Vec<_> = main_faces(faces).collect();
    // 有脸时看脸, 眼睛一带总该有细节。无从判断的给中间分: 任何严格度下都不会只因清晰度未知就落到淘汰线以下
    let unknown = main.is_empty() && m.featureless;
    let focus = if unknown { 0.45 } else if main.is_empty() { m.sharp } else { main.iter().map(|f| f.sharp).fold(0.0, f32::max) };
    let mut flag = |on: bool, b: u32| if on { bits |= b };
    flag(focus < 0.28, issue::BLUR);
    flag(m.clip_high > 0.06, issue::OVEREXPOSED);
    flag(m.clip_low > 0.35 || m.ev < -3.5, issue::UNDEREXPOSED);
    flag(m.smudge > 0.9, issue::SMUDGE);
    flag(m.utility, issue::UTILITY);
    let mut s = 0.45 * focus + 0.35 * (m.aesthetic * 0.5 + 0.5).clamp(0.0, 1.0) + 0.20;
    if !main.is_empty() {
        let n = main.len() as f32;
        let eyes = main.iter().map(|f| f.eyes_open).fold(1.0, f32::min);
        let gaze = main.iter().map(|f| f.gaze).sum::<f32>() / n;
        let q = main.iter().map(|f| f.quality).sum::<f32>() / n;
        flag(eyes < 0.35, issue::EYES_CLOSED);
        flag(gaze < 0.35, issue::LOOKING_AWAY);
        s = 0.30 * focus + 0.20 * (m.aesthetic * 0.5 + 0.5).clamp(0.0, 1.0) + 0.25 * eyes + 0.10 * gaze + 0.15 * q;
    }
    for (b, k) in [(issue::BLUR, 0.45), (issue::EYES_CLOSED, 0.6), (issue::OVEREXPOSED, 0.8), (issue::UNDEREXPOSED, 0.85), (issue::UTILITY, 0.5), (issue::SMUDGE, 0.85)] {
        if bits & b != 0 {
            s *= k;
        }
    }
    (s.clamp(0.0, 1.0), bits)
}

pub struct Shot {
    pub id: i64,
    pub taken: f64,
    pub score: f32,
    pub issues: u32,
    pub print: Vec<f32>,
    pub camera: String,
}

pub struct Verdict {
    pub id: i64,
    /// 同组共享的代表 id; 单张为 0
    pub group: i64,
    pub suggestion: i8,
    pub issues: u32,
}

/// 两个矩形 (x, y, 宽, 高) 的交并比
pub fn overlap(a: &[f32; 4], b: &[f32; 4]) -> f32 {
    let side = |i: usize| ((a[i] + a[i + 2]).min(b[i] + b[i + 2]) - a[i].max(b[i])).max(0.0);
    let both = side(0) * side(1);
    both / (a[2] * a[3] + b[2] * b[3] - both).max(1e-9)
}

pub(crate) fn cosine(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() || a.is_empty() {
        return 0.0;
    }
    let mut l = [0f32; 8];
    let (ca, cb) = (a.chunks_exact(8), b.chunks_exact(8));
    let tail: f32 = ca.remainder().iter().zip(cb.remainder()).map(|(x, y)| x * y).sum();
    for (x, y) in ca.zip(cb) {
        for i in 0..8 {
            l[i] += x[i] * y[i];
        }
    }
    l.iter().sum::<f32>() + tail
}

pub fn normalize(v: &mut [f32]) {
    let n = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    if n > 1e-9 {
        v.iter_mut().for_each(|x| *x /= n);
    }
}

/// `s` 是否与紧挨在它前面的 `near` 属于同一次连拍。与其中最像的一张比较
fn same_burst(near: &[Shot], s: &Shot) -> bool {
    let dt = near.last().map_or(f64::MAX, |p| s.taken - p.taken);
    let sim = near.iter().map(|p| cosine(&s.print, &p.print)).fold(0.0, f32::max);
    if s.camera.is_empty() {
        // 没有机型多半也没有拍摄时间, 用的是文件时间: 一起下载的照片会挤在同一秒。只认几乎一样的
        return dt <= 60.0 && sim > 0.97;
    }
    if s.print.is_empty() || near.iter().all(|p| p.print.is_empty()) {
        return dt <= 0.5;
    }
    // 1 秒内只要构图没大变; 1 分钟内需几乎相同
    (dt <= 1.0 && sim > 0.75) || (dt <= 60.0 && sim > 0.90)
}

/// `strictness` 0..1: 越高, 建议保留的越少。`shots` 须按机身、时间排序。
pub fn judge(shots: &[Shot], strictness: f32) -> Vec<Verdict> {
    let mut out = Vec::with_capacity(shots.len());
    let mut i = 0;
    while i < shots.len() {
        let mut j = i + 1;
        while j < shots.len() && shots[j].camera == shots[i].camera {
            let near = &shots[i.max(j.saturating_sub(8))..j];
            if !same_burst(near, &shots[j]) {
                // 糊得厉害或闪光没亮的一张, 特征会与前后都不像。只要 1 秒内后面还有同组的, 它就是夹在连拍中间的
                let last = shots[j - 1].taken;
                let next = (j + 1..shots.len().min(j + 6))
                    // 没有机型时时间不可靠, 夹在中间说明不了什么
                    .take_while(|&k| !shots[k].camera.is_empty() && shots[k].camera == shots[i].camera && shots[k].taken - last <= 1.0)
                    .find(|&k| !shots[k].print.is_empty() && same_burst(near, &shots[k]));
                match next {
                    Some(k) => j = k,
                    None => break,
                }
            }
            j += 1;
        }
        let g = &shots[i..j];
        let keep = if g.len() < 2 { 1 } else { ((g.len() as f32 * (0.4 - 0.3 * strictness)).round() as usize).max(1) };
        let mut order: Vec<usize> = (0..g.len()).collect();
        order.sort_by(|&a, &b| g[b].score.total_cmp(&g[a].score));
        let pass = 0.40 + 0.30 * strictness;
        let mut sug = vec![0i8; g.len()];
        for (rank, &k) in order.iter().enumerate() {
            let s = &g[k];
            let blurred = s.issues & issue::BLUR != 0;
            // 闭眼判断的准确度没有用标注照片验证过: 只降低评分和不主动建议选中, 不能单凭它 (或被它拉低的评分) 建议淘汰
            let closed = s.issues & issue::EYES_CLOSED != 0;
            // 过曝无法挽回, 不主动建议选中, 留给人判断; 欠曝的 RAW 往往能救, 不受限
            let doubtful = s.issues & (issue::OVEREXPOSED | issue::UTILITY | issue::LOOKING_AWAY) != 0;
            sug[k] = if rank < keep && s.score >= pass && !blurred && !closed && !(doubtful && g.len() < 2) {
                1
            } else if blurred || (!closed && s.score < 0.25 + 0.15 * strictness) || (rank >= keep && g.len() > 1) {
                // 组内最佳即便有瑕疵也不直接淘汰, 留给人决定
                if rank == 0 && g.len() > 1 { 0 } else { -1 }
            } else {
                0
            };
        }
        for (k, s) in g.iter().enumerate() {
            let dup = if g.len() > 1 && sug[k] == -1 { issue::DUPLICATE } else { 0 };
            out.push(Verdict { id: s.id, group: if g.len() > 1 { g[0].id } else { 0 }, suggestion: sug[k], issues: s.issues & !issue::DUPLICATE | dup });
        }
        i = j;
    }
    out
}

/// 人脸聚类: 质量高的脸先建类心, 再合并相近类。返回每张脸的类别号 (0 起)。
/// `threshold` 是余弦相似度, 取决于嵌入模型。
pub fn cluster(emb: &[Vec<f32>], quality: &[f32], threshold: f32) -> Vec<usize> {
    let mut order: Vec<usize> = (0..emb.len()).collect();
    order.sort_by(|&a, &b| quality[b].total_cmp(&quality[a]));
    struct C { sum: Vec<f32>, unit: Vec<f32> }
    let mut cs: Vec<C> = vec![];
    let mut label = vec![0; emb.len()];
    for i in order {
        let best = cs.iter().enumerate().map(|(k, c)| (k, cosine(&c.unit, &emb[i]))).max_by(|a, b| a.1.total_cmp(&b.1));
        let k = match best {
            Some((k, s)) if s >= threshold => k,
            _ => {
                cs.push(C { sum: vec![0.0; emb[i].len()], unit: emb[i].clone() });
                cs.len() - 1
            }
        };
        label[i] = k;
        let c = &mut cs[k];
        if c.sum.len() == emb[i].len() {
            c.sum.iter_mut().zip(&emb[i]).for_each(|(a, b)| *a += b);
            c.unit.clone_from(&c.sum);
            normalize(&mut c.unit);
        }
    }
    let mut parent: Vec<usize> = (0..cs.len()).collect();
    fn root(p: &mut [usize], mut i: usize) -> usize {
        while p[i] != i { p[i] = p[p[i]]; i = p[i]; }
        i
    }
    // 从最像的一对开始合并, 每次都用合并后的类心再比一次: 只看两两相近的话,
    // 甲像乙、乙像丙, 一路连下去会把毫不相像的人并成一个
    let mut near: Vec<(f32, usize, usize)> = vec![];
    for a in 0..cs.len() {
        near.extend((a + 1..cs.len()).map(|b| (cosine(&cs[a].unit, &cs[b].unit), a, b)).filter(|n| n.0 > threshold + 0.03));
    }
    near.sort_by(|a, b| b.0.total_cmp(&a.0));
    for (_, a, b) in near {
        let (x, y) = (root(&mut parent, a), root(&mut parent, b));
        if x != y && cosine(&cs[x].unit, &cs[y].unit) > threshold + 0.03 {
            let (x, y) = (x.min(y), x.max(y));
            parent[y] = x;
            let sum = std::mem::take(&mut cs[y].sum);
            cs[x].sum.iter_mut().zip(&sum).for_each(|(a, b)| *a += b);
            cs[x].unit = cs[x].sum.clone();
            normalize(&mut cs[x].unit);
        }
    }
    let mut names = std::collections::HashMap::new();
    label.iter().map(|&l| { let r = root(&mut parent, l); let n = names.len(); *names.entry(r).or_insert(n) }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn shot(id: i64, t: f64, score: f32, issues: u32, p: [f32; 2]) -> Shot {
        let mut p = p.to_vec(); normalize(&mut p);
        Shot { id, taken: t, score, issues, print: p, camera: "x".into() }
    }
    #[test]
    fn blurry_frame_does_not_split_burst() {
        let v = judge(&[shot(1, 0.0, 0.9, 0, [1.0, 0.0]), shot(2, 0.3, 0.2, issue::BLUR, [0.8, 0.6]), shot(3, 0.6, 0.8, 0, [1.0, -0.1])], 0.5);
        assert_eq!(v.iter().map(|v| v.group).collect::<Vec<_>>(), [1, 1, 1]);
        assert_eq!(v.iter().map(|v| v.suggestion).collect::<Vec<_>>(), [1, -1, -1]);
    }
    #[test]
    fn bursts_and_downloads() {
        // 糊到与前后都不像, 仍在同一组; 但 1 秒外的不能这样接上
        let blur = |gap| judge(&[shot(1, 0.0, 0.9, 0, [1.0, 0.0]), shot(2, 0.2, 0.2, issue::BLUR, [0.0, 1.0]), shot(3, gap, 0.8, 0, [1.0, 0.0])], 0.5);
        assert_eq!(blur(1.0).iter().map(|v| (v.group, v.suggestion)).collect::<Vec<_>>(), [(1, 1), (1, -1), (1, -1)]);
        assert_eq!(blur(1.5).iter().map(|v| v.group).collect::<Vec<_>>(), [0, 0, 0]);
        // 没有拍摄信息的下载照片: 构图相似的两个人不能算重复
        let file = |id, p| Shot { camera: String::new(), ..shot(id, 0.0, 0.8, 0, p) };
        assert!(judge(&[file(1, [1.0, 0.0]), file(2, [0.95, 0.312])], 0.5).iter().all(|v| v.group == 0 && v.suggestion == 1));
        assert!(judge(&[file(1, [1.0, 0.0]), file(2, [1.0, 0.0])], 0.5).iter().all(|v| v.group == 1));
        // 同一秒下载的两张相同照片之间夹着无关的一张, 不能连成一组
        assert!(judge(&[file(1, [1.0, 0.0]), file(2, [0.0, 1.0]), file(3, [1.0, 0.0])], 0.5).iter().all(|v| v.group == 0 && v.suggestion == 1));
    }
    #[test]
    fn overexposed_single_is_left_to_human() {
        assert_eq!(judge(&[shot(1, 0.0, 0.75, issue::OVEREXPOSED, [1.0, 0.0])], 0.5)[0].suggestion, 0);
        assert_eq!(judge(&[shot(1, 0.0, 0.75, issue::UNDEREXPOSED, [1.0, 0.0])], 0.5)[0].suggestion, 1);
    }
    #[test]
    fn burst_keeps_best_and_flags_rest() {
        let v = judge(&[shot(1, 0.0, 0.6, 0, [1.0, 0.0]), shot(2, 0.3, 0.9, 0, [1.0, 0.05]), shot(3, 0.6, 0.8, issue::EYES_CLOSED, [1.0, 0.0]), shot(4, 500.0, 0.8, 0, [0.0, 1.0])], 0.8);
        assert_eq!(v.iter().map(|v| v.suggestion).collect::<Vec<_>>(), [-1, 1, -1, 1]);
        assert_eq!(v.iter().map(|v| v.group).collect::<Vec<_>>(), [1, 1, 1, 0]);
        assert!(v[0].issues & issue::DUPLICATE != 0 && v[1].issues == 0);
    }
    #[test]
    fn flawed_burst_never_rejects_everything() {
        let v = judge(&[shot(1, 0.0, 0.2, issue::BLUR, [1.0, 0.0]), shot(2, 0.2, 0.3, issue::BLUR, [1.0, 0.0])], 1.0);
        assert!(v.iter().any(|v| v.suggestion >= 0));
    }
    #[test]
    fn bystander_blink_is_ignored() {
        let main = FaceInfo { rect: [0.3, 0.3, 0.3, 0.3], quality: 0.8, eyes_open: 1.0, gaze: 1.0, sharp: 0.9, ..Default::default() };
        let bg = FaceInfo { rect: [0.0, 0.0, 0.03, 0.03], eyes_open: 0.0, ..Default::default() };
        let (s, bits) = evaluate(&Metrics { sharp: 0.5, aesthetic: 0.4, ..Default::default() }, &[main, bg]);
        assert!(bits == 0 && s > 0.75, "{s} {bits}");
    }
    #[test]
    fn featureless_is_not_blurry() {
        let one = |m: &Metrics, faces: &[FaceInfo], strictness| {
            let (score, issues) = evaluate(m, faces);
            (issues & issue::BLUR != 0, judge(&[shot(1, 0.0, score, issues, [1.0, 0.0])], strictness)[0].suggestion)
        };
        // 美学分取最低: 任何严格度都不建议淘汰, 默认严格度下留给人决定
        let fog = Metrics { featureless: true, aesthetic: -1.0, ..Default::default() };
        for strictness in [0.0, 0.5, 1.0] {
            let (blur, suggestion) = one(&fog, &[], strictness);
            assert!(!blur && suggestion >= 0, "{strictness} {suggestion}");
            assert_eq!(one(&Metrics { featureless: false, ..fog.clone() }, &[], strictness), (true, -1));
        }
        assert_eq!(one(&fog, &[], 0.5), (false, 0));
        // 背景是雾, 脸却糊了: 仍以脸为准
        let face = FaceInfo { rect: [0.3, 0.3, 0.3, 0.3], quality: 0.8, eyes_open: 1.0, gaze: 1.0, sharp: 0.1, ..Default::default() };
        assert_eq!(one(&fog, &[face], 0.5), (true, -1));
    }
    #[test]
    fn clusters_separate_people() {
        let mk = |a: f32| { let mut v = vec![a.cos(), a.sin()]; normalize(&mut v); v };
        let e: Vec<_> = [0.0, 0.05, 1.5, 1.55, 0.02].map(mk).into();
        let l = cluster(&e, &[0.9, 0.5, 0.8, 0.4, 0.3], 0.95);
        assert!(l[0] == l[1] && l[1] == l[4] && l[2] == l[3] && l[0] != l[2]);
    }
    /// 单张闭眼留给人判断, 不建议淘汰也不建议选中; 连拍里另有更好的才淘汰
    #[test]
    fn closed_eyes_alone_never_reject() {
        for strictness in [0.0, 0.5, 1.0] {
            let v = judge(&[shot(1, 0.0, 0.05, issue::EYES_CLOSED, [1.0, 0.0]), shot(2, 900.0, 0.9, issue::EYES_CLOSED, [1.0, 0.0]), shot(3, 1800.0, 0.05, issue::EYES_CLOSED | issue::BLUR, [1.0, 0.0])], strictness);
            assert_eq!(v.iter().map(|v| v.suggestion).collect::<Vec<_>>(), [0, 0, -1]);
        }
        let v = judge(&[shot(1, 0.0, 0.3, issue::EYES_CLOSED, [1.0, 0.0]), shot(2, 0.3, 0.8, 0, [1.0, 0.0])], 0.5);
        assert_eq!((v[0].suggestion, v[1].suggestion), (-1, 1));
    }
    /// 六组脸依次相近, 首尾相差 145°: 不能因为中间逐个相近就连成一个人
    #[test]
    fn chain_of_lookalikes_is_not_one_person() {
        let mk = |deg: f32| vec![deg.to_radians().cos(), deg.to_radians().sin()];
        // 高质量的脸每隔 29° 各立一类 (cos < 0.88), 其余把类心往中间拉到相隔约 24° (cos > 0.91)
        let mut e: Vec<_> = (0..6).map(|i| mk(29.0 * i as f32)).collect();
        for i in 0..6 { e.extend((0..30).map(|_| mk(29.0 * i as f32 + 5.0 * (2.5 - i as f32)))); }
        let q: Vec<_> = (0..e.len()).map(|i| if i < 6 { 0.9 } else { 0.5 }).collect();
        let l = cluster(&e, &q, 0.88);
        assert!(l[0] != l[5] && l[0] == l[6], "首尾相似度 {:.2} 却是同一人", cosine(&e[0], &e[5]));
    }
}
