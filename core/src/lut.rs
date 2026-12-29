//! .cube 解析与曲线插值。
#[derive(Debug)]
pub struct Cube {
    /// 边长
    pub size: usize,
    /// RGBA, R 变化最快
    pub values: Vec<f32>,
    /// 首末格点对应的输入值, 默认 0 与 1
    pub lo: [f32; 3],
    pub hi: [f32; 3],
}

/// 1D LUT 展开成 3D。
pub fn parse_cube(text: &str) -> Result<Cube, String> {
    let (mut n3, mut n1, mut data) = (0usize, 0usize, Vec::<[f32; 3]>::new());
    let (mut lo, mut hi) = ([0f32; 3], [1f32; 3]);
    // 有些软件导出的 .cube 带 UTF-8 BOM
    for (no, line) in text.trim_start_matches('\u{feff}').lines().enumerate() {
        let line = line.split('#').next().unwrap().trim();
        let mut w = line.split_whitespace();
        let Some(k) = w.next() else { continue };
        let nums = || -> Result<[f32; 3], String> {
            let v: Vec<f32> = line.split_whitespace().filter_map(|s| s.parse().ok()).collect();
            if v.len() == 3 && v.iter().all(|x| x.is_finite()) { Ok([v[0], v[1], v[2]]) } else { Err(format!("第 {} 行格式错误", no + 1)) }
        };
        match k {
            "TITLE" => {}
            "LUT_3D_SIZE" | "LUT_1D_SIZE" => {
                let n = w.next().and_then(|s| s.parse().ok()).ok_or("LUT 尺寸无效")?;
                if k == "LUT_3D_SIZE" { n3 = n } else { n1 = n }
            }
            "DOMAIN_MIN" => lo = nums()?,
            "DOMAIN_MAX" => hi = nums()?,
            // DaVinci Resolve 的写法: 三个通道共用一对数
            "LUT_3D_INPUT_RANGE" | "LUT_1D_INPUT_RANGE" => {
                let v: Vec<f32> = w.filter_map(|s| s.parse().ok()).collect();
                let [a, b] = v[..] else { return Err(format!("第 {} 行格式错误", no + 1)) };
                (lo, hi) = ([a; 3], [b; 3]);
            }
            _ if k.starts_with(|c: char| c.is_ascii_alphabetic()) => {}
            _ => data.push(nums()?),
        }
    }
    if (0..3).any(|c| !(hi[c] - lo[c] > 1e-6 && lo[c].is_finite() && hi[c].is_finite())) {
        return Err("LUT 输入范围无效".into());
    }
    if (2..=129).contains(&n3) && data.len() == n3 * n3 * n3 {
        return Ok(Cube { size: n3, values: data.iter().flat_map(|c| [c[0], c[1], c[2], 1.0]).collect(), lo, hi });
    }
    if (2..=65536).contains(&n1) && data.len() == n1 {
        const N: usize = 33;
        let at = |i: usize, c: usize| {
            let f = i as f32 / (N - 1) as f32 * (n1 - 1) as f32;
            let a = (f as usize).min(n1 - 2);
            data[a][c] + (data[a + 1][c] - data[a][c]) * (f - a as f32)
        };
        return Ok(Cube { size: N, values: (0..N * N * N).flat_map(|i| [at(i % N, 0), at(i / N % N, 1), at(i / N / N, 2), 1.0]).collect(), lo, hi });
    }
    Err("LUT 数据量与声明尺寸不符".into())
}

/// 单调三次 (Fritsch–Carlson) 曲线, 控制点过冲时不会产生色阶反转。
pub fn curve(points: &[(f32, f32)], out: &mut [f32]) {
    let mut p: Vec<(f32, f32)> = points.iter().copied().filter(|p| p.0.is_finite() && p.1.is_finite()).collect();
    p.sort_by(|a, b| a.0.total_cmp(&b.0));
    p.dedup_by(|a, b| (a.0 - b.0).abs() < 1e-4);
    let last = (out.len() - 1) as f32;
    if p.len() < 2 {
        out.iter_mut().enumerate().for_each(|(i, v)| *v = i as f32 / last);
        return;
    }
    let n = p.len();
    let d: Vec<f32> = p.windows(2).map(|w| (w[1].1 - w[0].1) / (w[1].0 - w[0].0)).collect();
    let mut m = vec![0f32; n];
    m[0] = d[0];
    m[n - 1] = d[n - 2];
    for i in 1..n - 1 {
        m[i] = if d[i - 1] * d[i] <= 0.0 { 0.0 } else { (d[i - 1] + d[i]) / 2.0 };
    }
    for i in 0..n - 1 {
        if d[i] == 0.0 {
            (m[i], m[i + 1]) = (0.0, 0.0);
            continue;
        }
        let (a, b) = (m[i] / d[i], m[i + 1] / d[i]);
        let s = a * a + b * b;
        if s > 9.0 {
            let t = 3.0 / s.sqrt();
            (m[i], m[i + 1]) = (t * a * d[i], t * b * d[i]);
        }
    }
    let mut k = 0;
    for (i, v) in out.iter_mut().enumerate() {
        let x = i as f32 / last;
        *v = if x <= p[0].0 { p[0].1 } else if x >= p[n - 1].0 { p[n - 1].1 } else {
            while x > p[k + 1].0 { k += 1 }
            let h = p[k + 1].0 - p[k].0;
            let t = (x - p[k].0) / h;
            let (t2, t3) = (t * t, t * t * t);
            (2.0 * t3 - 3.0 * t2 + 1.0) * p[k].1 + (t3 - 2.0 * t2 + t) * h * m[k] + (3.0 * t2 - 2.0 * t3) * p[k + 1].1 + (t3 - t2) * h * m[k + 1]
        }.clamp(0.0, 1.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bom() {
        assert!(parse_cube("\u{feff}LUT_1D_SIZE 2\n0 0 0\n1 1 1").is_ok());
    }
    #[test]
    fn cube() {
        let t = "TITLE \"x\"\nLUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
        let c = parse_cube(t).unwrap();
        assert_eq!((c.size, c.values.len(), &c.values[4..8], c.lo, c.hi), (2, 32, &[1.0, 0.0, 0.0, 1.0][..], [0.0; 3], [1.0; 3]));
        assert!(parse_cube("LUT_3D_SIZE 2\n0 0 0").is_err());
        assert!(parse_cube("LUT_3D_SIZE 99999999\n0 0 0").is_err());
        assert_eq!(parse_cube("LUT_1D_SIZE 2\n0 0 0\n1 1 1").unwrap().size, 33);
    }
    #[test]
    fn cube_domain() {
        let grid = "0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
        let c = parse_cube(&format!("LUT_3D_SIZE 2\nDOMAIN_MIN -0.1 0 0\nDOMAIN_MAX 1.5 2 1\n{grid}")).unwrap();
        assert_eq!((c.lo, c.hi), ([-0.1, 0.0, 0.0], [1.5, 2.0, 1.0]));
        let c = parse_cube("LUT_1D_SIZE 2\nLUT_1D_INPUT_RANGE 0.25 0.75\n0 0 0\n1 1 1").unwrap();
        assert_eq!((c.lo, c.hi, c.size), ([0.25; 3], [0.75; 3], 33));
        assert!(parse_cube(&format!("LUT_3D_SIZE 2\nDOMAIN_MIN 1 1 1\n{grid}")).is_err());
        assert!(parse_cube(&format!("LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 0\n{grid}")).is_err());
    }
    #[test]
    fn curve_is_monotone() {
        let mut o = [0f32; 256];
        curve(&[(0.0, 0.0), (0.4, 0.1), (0.5, 0.9), (1.0, 1.0)], &mut o);
        assert!(o.windows(2).all(|w| w[1] >= w[0] - 1e-6));
        curve(&[], &mut o);
        assert!((o[128] - 128.0 / 255.0).abs() < 1e-6);
    }
}
