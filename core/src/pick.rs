//! 自动选图: 从一批照片里挑出最好的 N 张, 兼顾评分与多样性。
//!
//! 贪心: 每次取「评分 − 与已选照片的相似 − 时间上的扎堆 + 新出现的人物」最高的一张。
//! 随着已选增多, 每张的得分只降不升, 所以只需重算排在最前面的 (惰性贪心)。
//! 只读评分与分组的结果, 与 cull::evaluate / cull::judge 的实现无关。
use crate::cull::{cosine, issue};
use serde::Deserialize;
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap, HashSet},
};

/// 有这些问题的照片默认不选。闭眼不在其中: 判断还没有验证过, 只通过评分影响先后
pub const FLAWED: u32 = issue::BLUR | issue::UTILITY;
/// 与某张入选照片的相似度到了这个程度, 才说它是「画面相近」
const ALIKE: f32 = 0.85;

#[derive(Clone, Default)]
pub struct Photo {
    pub id: i64,
    pub taken: f64,
    pub score: f32,
    pub issues: u32,
    /// 连拍组, 单张为 0
    pub group: i64,
    /// 用户已有的标记
    pub flag: i8,
    /// 单位长度的画面特征, 可为空
    pub print: Vec<f32>,
    pub people: Vec<i64>,
}

#[derive(Clone, Deserialize)]
#[serde(default)]
pub struct Options {
    /// 张数; 为空时按 percent
    pub count: Option<usize>,
    pub percent: f32,
    /// 每组连拍最多几张
    pub per_burst: usize,
    /// 尽量让每个人物都出现
    pub people: bool,
    /// 张数不够时用有瑕疵的补足
    pub flawed: bool,
}
impl Default for Options {
    fn default() -> Self {
        Options { count: None, percent: 10.0, per_burst: 1, people: true, flawed: false }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Burst { Single, Best, Extra }

#[derive(Debug, PartialEq)]
pub struct Pick {
    /// photos 中的下标
    pub at: usize,
    /// 用户原本就选中的
    pub kept: bool,
    pub burst: Burst,
    /// 选到这张时首次出现的人物
    pub people: Vec<i64>,
}

#[derive(Debug, PartialEq)]
pub struct Left {
    pub at: usize,
    /// rejected / flawed / burst / similar / lower
    pub why: &'static str,
    /// 与它最接近的入选照片
    pub like: Option<usize>,
}

#[derive(Debug, Default, PartialEq)]
pub struct Outcome {
    pub target: usize,
    /// 按拍摄时间
    pub picks: Vec<Pick>,
    pub left: Vec<Left>,
}

/// 一张照片与「前 seen 张已选」的关系
#[derive(Clone)]
struct Near { seen: usize, sim: f32, like: Option<usize>, gap: f64 }

struct Space<'a> { photos: &'a [Photo], clock: Vec<f64> }
impl Space<'_> {
    fn update(&self, i: usize, n: &mut Near, chosen: &[usize]) {
        for &p in &chosen[n.seen..] {
            let s = cosine(&self.photos[i].print, &self.photos[p].print);
            if s > n.sim {
                (n.sim, n.like) = (s, Some(p));
            }
            n.gap = n.gap.min((self.clock[i] - self.clock[p]).abs());
        }
        n.seen = chosen.len();
    }
    /// 所有未入选的都比到最新, 多核并行
    fn sweep(&self, near: &mut [Near], chosen: &[usize], picked: &[bool]) {
        let step = near.len().div_ceil(std::thread::available_parallelism().map_or(1, |n| n.get())).max(1);
        std::thread::scope(|s| {
            for (k, part) in near.chunks_mut(step).enumerate() {
                s.spawn(move || {
                    for (j, n) in part.iter_mut().enumerate() {
                        let i = k * step + j;
                        if !picked[i] && self.photos[i].flag == 0 {
                            self.update(i, n, chosen);
                        }
                    }
                });
            }
        });
    }
}

/// 会先把 photos 按时间排序, 返回的下标以排序后为准。结果只取决于内容, 与传入次序无关。
pub fn choose(photos: &mut [Photo], o: &Options) -> Outcome {
    for p in photos.iter_mut() {
        p.score = if p.score.is_finite() { p.score } else { 0.0 };
        p.taken = if p.taken.is_finite() { p.taken } else { 0.0 };
    }
    photos.sort_by(|a, b| a.taken.total_cmp(&b.taken).then(a.id.cmp(&b.id)));
    let photos = &*photos;
    let target = o.count.unwrap_or_else(|| ((photos.len() as f32 * o.percent.clamp(0.0, 100.0) / 100.0).round() as usize).max(1)).min(photos.len());

    // 「拍摄中」的时间: 停拍超过 10 分钟只算 10 分钟, 隔夜或换场不会吃掉名额
    let mut clock = vec![0f64; photos.len()];
    for i in 1..photos.len() {
        clock[i] = clock[i - 1] + (photos[i].taken - photos[i - 1].taken).min(600.0);
    }
    let spacing = clock.last().copied().unwrap_or(0.0) / target.max(1) as f64;
    let space = Space { photos, clock };

    let mut near = vec![Near { seen: 0, sim: 0.0, like: None, gap: f64::MAX }; photos.len()];
    let mut chosen: Vec<usize> = vec![];
    let mut picked = vec![false; photos.len()];
    let mut firsts: Vec<Vec<i64>> = vec![];
    let mut used: HashMap<i64, usize> = HashMap::new();
    let mut met: HashSet<i64> = HashSet::new();
    let mut take = |i: usize, chosen: &mut Vec<usize>, met: &mut HashSet<i64>, used: &mut HashMap<i64, usize>| {
        firsts.push(photos[i].people.iter().copied().filter(|p| met.insert(*p)).collect());
        *used.entry(photos[i].group).or_default() += 1;
        chosen.push(i);
    };
    // 用户选中的一定保留, 并占用名额
    for i in (0..photos.len()).filter(|&i| photos[i].flag > 0) {
        take(i, &mut chosen, &mut met, &mut used);
        picked[i] = true;
    }
    let kept = chosen.len();
    let value = |i: usize, n: &Near, met: &HashSet<i64>| -> i64 {
        let p = &photos[i];
        let mut v = p.score - 0.5 * ((n.sim - 0.6) / 0.4).clamp(0.0, 1.0);
        if spacing > 0.0 {
            v -= 0.15 * (1.0 - n.gap / spacing).max(0.0) as f32;
        }
        if o.people {
            v += 0.3 * p.people.iter().filter(|p| !met.contains(p)).count().min(2) as f32;
        }
        // 有瑕疵的永远排在没有瑕疵的后面
        if p.issues & FLAWED != 0 {
            v -= 3.0;
        }
        (v as f64 * 1e6) as i64
    };
    // (得分, 下标, 算这个得分时的已选张数)
    let mut heap: BinaryHeap<(i64, Reverse<usize>, usize)> =
        (0..photos.len()).filter(|&i| photos[i].flag == 0 && (o.flawed || photos[i].issues & FLAWED == 0)).map(|i| (value(i, &near[i], &met), Reverse(i), 0)).collect();
    while chosen.len() < target {
        let Some((_, Reverse(i), when)) = heap.pop() else { break };
        let g = photos[i].group;
        if g != 0 && used.get(&g).copied().unwrap_or(0) >= o.per_burst.max(1) {
            continue;
        }
        if when < chosen.len() {
            space.update(i, &mut near[i], &chosen);
            heap.push((value(i, &near[i], &met), Reverse(i), chosen.len()));
            continue;
        }
        take(i, &mut chosen, &mut met, &mut used);
        picked[i] = true;
        // 选得多时隔一阵统一比对一次: 不影响结果, 只是把逐张比较变成并行
        if chosen.len() % 64 == 0 {
            space.sweep(&mut near, &chosen, &picked);
        }
    }

    // 落选的逐张与全部入选照片比较, 才说得出和哪张相近
    space.sweep(&mut near, &chosen, &picked);

    let mut groups: HashMap<i64, Vec<usize>> = HashMap::new();
    for (i, p) in photos.iter().enumerate().filter(|(_, p)| p.group != 0) {
        groups.entry(p.group).or_default().push(i);
    }
    let burst = |i: usize| match groups.get(&photos[i].group) {
        Some(g) if g.len() > 1 => {
            let best = g.iter().copied().filter(|&k| photos[k].flag >= 0).max_by(|&a, &b| photos[a].score.total_cmp(&photos[b].score).then(b.cmp(&a)));
            if best == Some(i) { Burst::Best } else { Burst::Extra }
        }
        _ => Burst::Single,
    };
    let left = (0..photos.len()).filter(|&i| !picked[i]).map(|i| {
        let p = &photos[i];
        if p.flag < 0 {
            return Left { at: i, why: "rejected", like: None };
        }
        let alike = near[i].like.filter(|_| near[i].sim >= ALIKE);
        // 同组有入选的, 就指向同组里最像的那张
        let mate = groups.get(&p.group).and_then(|g| g.iter().copied().filter(|&k| picked[k]).max_by(|&a, &b| cosine(&p.print, &photos[a].print).total_cmp(&cosine(&p.print, &photos[b].print)).then(b.cmp(&a))));
        let why = if p.issues & FLAWED != 0 { "flawed" } else if mate.is_some() { "burst" } else if alike.is_some() { "similar" } else { "lower" };
        Left { at: i, why, like: mate.or(alike) }
    }).collect();
    let mut picks: Vec<Pick> = chosen.iter().zip(firsts).enumerate().map(|(n, (&at, people))| Pick { at, kept: n < kept, burst: burst(at), people }).collect();
    picks.sort_by_key(|p| p.at);
    Outcome { target, picks, left }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cull::normalize;

    fn photo(id: i64, taken: f64, score: f32, print: &[f32]) -> Photo {
        let mut print = print.to_vec();
        normalize(&mut print);
        Photo { id, taken, score, print, ..Default::default() }
    }
    fn n(count: usize) -> Options { Options { count: Some(count), ..Default::default() } }
    fn ids(p: &[Photo], o: &Outcome) -> Vec<i64> { o.picks.iter().map(|k| p[k.at].id).collect() }
    fn why(p: &[Photo], o: &Outcome, id: i64) -> (&'static str, Option<i64>) {
        o.left.iter().find(|l| p[l.at].id == id).map(|l| (l.why, l.like.map(|k| p[k].id))).unwrap()
    }

    #[test]
    fn prefers_variety_over_near_identical() {
        // 1–3 几乎一样且分最高, 但不在同一组; 只按分数会全选它们
        let mut p = vec![photo(1, 0.0, 0.90, &[1.0, 0.0, 0.0]), photo(2, 100.0, 0.89, &[1.0, 0.02, 0.0]), photo(3, 200.0, 0.88, &[1.0, 0.0, 0.02]), photo(4, 300.0, 0.70, &[0.0, 1.0, 0.0]), photo(5, 400.0, 0.65, &[0.0, 0.0, 1.0])];
        let o = choose(&mut p, &n(3));
        assert_eq!(ids(&p, &o), [1, 4, 5]);
        assert_eq!(why(&p, &o, 2), ("similar", Some(1)));
    }
    #[test]
    fn burst_quota() {
        let mut p: Vec<_> = (0..6).map(|i| Photo { group: 1, ..photo(i + 1, i as f64, 0.5 + i as f32 * 0.05, &[1.0, 0.1 * i as f32]) }).collect();
        p.push(photo(9, 50.0, 0.3, &[0.0, 1.0]));
        let o = choose(&mut p, &n(5));
        // 名额没用完也不突破每组上限
        assert_eq!(ids(&p, &o), [6, 9]);
        assert_eq!((o.target, o.picks[0].burst, o.picks[1].burst), (5, Burst::Best, Burst::Single));
        assert_eq!(why(&p, &o, 1), ("burst", Some(6)));
        let o = choose(&mut p, &Options { per_burst: 3, ..n(5) });
        assert_eq!(o.picks.len(), 4);
        assert_eq!(o.picks.iter().filter(|k| k.burst == Burst::Best).count(), 1);
    }
    #[test]
    fn spreads_over_time() {
        // 没有画面特征, 分数几乎相同: 不应全挤在开头
        let mut p: Vec<_> = (0..100).map(|i| photo(i, i as f64 * 30.0, 0.7 - i as f32 * 0.0005, &[])).collect();
        let o = choose(&mut p, &n(5));
        let mut bins: Vec<_> = ids(&p, &o).iter().map(|i| i / 25).collect();
        bins.dedup();
        assert_eq!(bins, [0, 1, 2, 3]);
    }
    #[test]
    fn flawed_only_when_asked_and_last() {
        let mut p: Vec<_> = (0..4).map(|i| Photo { issues: issue::BLUR, ..photo(i + 1, i as f64 * 99.0, 0.9, &[1.0, i as f32]) }).collect();
        let o = choose(&mut p, &n(3));
        assert!(o.picks.is_empty() && o.left.iter().all(|l| l.why == "flawed"));
        p.push(photo(9, 0.0, 0.01, &[1.0, 0.0]));
        assert_eq!(ids(&p.clone(), &choose(&mut p, &Options { flawed: true, ..n(1) })).len(), 1);
        let o = choose(&mut p, &Options { flawed: true, ..n(1) });
        assert_eq!(ids(&p, &o), [9]);
        assert_eq!(choose(&mut p, &Options { flawed: true, ..n(9) }).picks.len(), 5);
    }
    #[test]
    fn user_flags_are_respected() {
        let mut p = vec![photo(1, 0.0, 0.2, &[1.0, 0.0]), photo(2, 9.0, 0.9, &[1.0, 0.01]), photo(3, 99.0, 0.95, &[0.0, 1.0]), photo(4, 999.0, 0.5, &[-1.0, 0.0])];
        (p[0].flag, p[2].flag) = (1, -1);
        let o = choose(&mut p, &n(2));
        // 手动选中的占一个名额, 与它几乎一样的让位; 手动淘汰的不会被选
        assert_eq!(ids(&p, &o), [1, 4]);
        assert!(o.picks[0].kept && !o.picks[1].kept);
        assert_eq!(why(&p, &o, 3), ("rejected", None));
        // 手动选中的比要求的多: 全部保留, 不再添加
        p.iter_mut().for_each(|p| p.flag = 1);
        assert_eq!(choose(&mut p, &n(2)).picks.len(), 4);
        p.iter_mut().for_each(|p| p.flag = -1);
        assert!(choose(&mut p, &n(2)).picks.is_empty());
    }
    #[test]
    fn covers_people() {
        let mut p: Vec<_> = (0..10).map(|i| Photo { people: vec![1], ..photo(i, i as f64 * 60.0, 0.8, &[]) }).collect();
        p[7].people = vec![2];
        p[7].score = 0.55;
        let o = choose(&mut p, &n(2));
        assert!(ids(&p, &o).contains(&7) && o.picks.iter().any(|k| k.people == [2]));
        assert!(!ids(&p.clone(), &choose(&mut p, &Options { people: false, ..n(2) })).contains(&7));
    }
    #[test]
    fn sizes() {
        assert_eq!(choose(&mut [], &n(5)), Outcome::default());
        let mut p: Vec<_> = (0..40).map(|i| photo(i, i as f64, 0.5, &[])).collect();
        assert_eq!(choose(&mut p, &n(500)).picks.len(), 40);
        assert_eq!(choose(&mut p, &n(0)).picks.len(), 0);
        assert_eq!(choose(&mut p, &Options { percent: 25.0, ..Default::default() }).picks.len(), 10);
        assert_eq!(choose(&mut p, &Options { percent: 0.1, ..Default::default() }).picks.len(), 1);
        // 坏数值不会崩溃, 也不会被选
        (p[3].score, p[4].taken) = (f32::NAN, f64::NAN);
        assert_eq!(choose(&mut p, &n(40)).picks.len(), 40);
    }

    /// 可重复的伪随机照片: 约三成是连拍, 约一成有问题
    fn shoot(count: usize, dim: usize) -> Vec<Photo> {
        let mut seed = 7u64;
        let mut rnd = move || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 40) as f32 / (1u64 << 24) as f32
        };
        let (mut out, mut base, mut t, mut group) = (vec![], vec![0f32; dim], 0.0, 0);
        while out.len() < count {
            base.iter_mut().for_each(|b| *b = *b * 0.5 + rnd() - 0.3);
            t += 40.0 * rnd() as f64;
            let size = if rnd() < 0.1 { 4 } else { 1 };
            group += 1;
            for _ in 0..size {
                t += 0.3;
                let print: Vec<f32> = base.iter().map(|b| b + 0.1 * rnd()).collect();
                let issues = if rnd() < 0.1 { issue::BLUR } else { 0 };
                out.push(Photo { group: if size > 1 { group } else { 0 }, issues, people: vec![(rnd() * 20.0) as i64], ..photo(out.len() as i64, t, rnd(), &print) });
            }
        }
        out.truncate(count);
        out
    }
    #[test]
    fn same_answer_every_time() {
        let (mut a, o) = (shoot(1500, 32), Options { per_burst: 2, ..n(120) });
        let mut b = a.clone();
        b.reverse();
        let (x, y) = (choose(&mut a, &o), choose(&mut b, &o));
        assert_eq!(x, y);
        assert_eq!(x.picks.len(), 120);
        assert_eq!(x.picks.len() + x.left.len(), 1500);
        // 与每步都重算全部照片的朴素贪心结果一致
        assert_eq!(naive(&a, &o), ids(&a, &x));
    }
    /// 对照实现
    fn naive(p: &[Photo], o: &Options) -> Vec<i64> {
        let mut clock = vec![0f64];
        for w in p.windows(2) { clock.push(clock[clock.len() - 1] + (w[1].taken - w[0].taken).min(600.0)); }
        let spacing = clock[p.len() - 1] / o.count.unwrap() as f64;
        let mut c: Vec<usize> = vec![];
        while c.len() < o.count.unwrap() {
            let best = (0..p.len()).filter(|&i| !c.contains(&i) && p[i].issues == 0 && (p[i].group == 0 || c.iter().filter(|&&k| p[k].group == p[i].group).count() < o.per_burst)).max_by_key(|&i| {
                let sim = c.iter().map(|&k| cosine(&p[i].print, &p[k].print)).fold(0.0, f32::max);
                let gap = c.iter().map(|&k| (clock[i] - clock[k]).abs()).fold(f64::MAX, f64::min);
                let new = p[i].people.iter().filter(|q| !c.iter().any(|&k| p[k].people.contains(q))).count().min(2);
                let v = p[i].score - 0.5 * ((sim - 0.6) / 0.4).clamp(0.0, 1.0) - 0.15 * (1.0 - gap / spacing).max(0.0) as f32 + 0.3 * new as f32;
                ((v as f64 * 1e6) as i64, Reverse(i))
            });
            c.push(best.unwrap());
        }
        c.sort();
        c.iter().map(|&i| p[i].id).collect()
    }
    /// cargo test --release -- --ignored --nocapture pick_speed
    #[test]
    #[ignore]
    fn pick_speed() {
        let p = shoot(20_000, 768);
        for k in [30, 200, 2000, 10_000] {
            let mut q = p.clone();
            let t = std::time::Instant::now();
            let o = choose(&mut q, &n(k));
            println!("20000 选 {k}: {} 张, {:.0} ms", o.picks.len(), t.elapsed().as_secs_f64() * 1000.0);
        }
    }
}
