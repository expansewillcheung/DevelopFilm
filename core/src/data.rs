//! `film.bin` 读取。格式见 tools/build_film_data.py。
use serde::Deserialize;
use std::{collections::HashMap, sync::OnceLock};

static BLOB: &[u8] = include_bytes!("../data/film.bin");
/// 380–780 nm, 5 nm 间隔。
pub const BANDS: usize = 81;

#[derive(Deserialize)]
struct Entry {
    offset: usize,
    shape: Vec<usize>,
    half: bool,
}

#[derive(Deserialize, serde::Serialize, Clone, Debug)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub positive: bool,
    pub paper: bool,
    #[serde(rename = "use")]
    pub usage: String,
    pub antihalation: String,
    pub target_print: Option<String>,
    pub reference: String,
    pub viewing: String,
}

#[derive(Deserialize)]
struct Head {
    arrays: HashMap<String, Entry>,
    profiles: Vec<Profile>,
    filters: HashMap<String, HashMap<String, [f64; 3]>>,
}

pub struct FilmData {
    head: Head,
    body: &'static [u8],
}

pub fn half_to_f32(h: u16) -> f32 {
    let sign = ((h >> 15) as u32) << 31;
    let exp = ((h >> 10) & 0x1f) as u32;
    let man = (h & 0x3ff) as u32;
    match (exp, man) {
        (0, m) => f32::from_bits(sign) + (if sign != 0 { -1.0 } else { 1.0 }) * m as f32 * 2f32.powi(-24),
        (31, 0) => f32::from_bits(sign | 0x7f80_0000),
        (31, _) => f32::NAN,
        _ => f32::from_bits(sign | ((exp + 112) << 23) | (man << 13)),
    }
}

impl FilmData {
    pub fn get() -> &'static FilmData {
        static CELL: OnceLock<FilmData> = OnceLock::new();
        CELL.get_or_init(|| {
            assert_eq!(&BLOB[..4], b"DFFD");
            let n = u32::from_le_bytes(BLOB[4..8].try_into().unwrap()) as usize;
            let head = serde_json::from_slice(&BLOB[8..8 + n]).expect("film.bin 头损坏");
            FilmData { head, body: &BLOB[8 + n..] }
        })
    }

    pub fn profiles(&self) -> &[Profile] {
        &self.head.profiles
    }

    pub fn profile(&self, id: &str) -> Option<&Profile> {
        self.head.profiles.iter().find(|p| p.id == id)
    }

    pub fn array(&self, name: &str) -> Option<Vec<f32>> {
        let e = self.head.arrays.get(name)?;
        let n: usize = e.shape.iter().product();
        let b = &self.body[e.offset..];
        Some(if e.half {
            b[..n * 2].chunks_exact(2).map(|c| half_to_f32(u16::from_le_bytes([c[0], c[1]]))).collect()
        } else {
            b[..n * 4].chunks_exact(4).map(|c| f32::from_le_bytes(c.try_into().unwrap())).collect()
        })
    }

    /// 半精度数组的原始小端字节, 供大表边解码边计算。
    pub fn half_bytes(&self, name: &str) -> &'static [u8] {
        let e = self.head.arrays.get(name).filter(|e| e.half).unwrap_or_else(|| panic!("film.bin 缺少 {name}"));
        &self.body[e.offset..][..e.shape.iter().product::<usize>() * 2]
    }

    pub fn need(&self, name: &str) -> Vec<f32> {
        self.array(name).unwrap_or_else(|| panic!("film.bin 缺少 {name}"))
    }

    /// 放大机中性滤色 (C, M, Y), Kodak CC 单位。
    pub fn neutral_filters(&self, paper: &str, film: &str) -> [f64; 3] {
        self.head.filters.get(paper).and_then(|m| m.get(film)).copied().unwrap_or([0.0, 65.0, 55.0])
    }
}

#[cfg(test)]
mod tests {
    use super::half_to_f32;
    #[test]
    fn half() {
        assert_eq!(half_to_f32(0x3c00), 1.0);
        assert_eq!(half_to_f32(0xc000), -2.0);
        assert_eq!(half_to_f32(0x0001), 2f32.powi(-24));
        assert_eq!(half_to_f32(0x7bff), 65504.0);
    }
}
