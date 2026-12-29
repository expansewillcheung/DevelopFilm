//! 磁盘缓存: 按访问时间的 LRU 清理。只动带标记文件的目录, 防止误删用户数据。
use std::{fs, io, path::Path, time::SystemTime};

const MARKER: &str = ".developfilm-cache";

pub fn prepare(dir: &Path) -> io::Result<()> {
    fs::create_dir_all(dir)?;
    let m = dir.join(MARKER);
    if !m.exists() {
        // 已有内容却没有标记: 不是我们的目录
        if fs::read_dir(dir)?.next().is_some() {
            return Err(io::Error::other("目录非空且不是 DevelopFilm 缓存"));
        }
        fs::write(m, b"")?;
    }
    Ok(())
}

fn walk(dir: &Path, out: &mut Vec<(SystemTime, u64, std::path::PathBuf)>) -> io::Result<()> {
    for e in fs::read_dir(dir)? {
        let e = e?;
        let t = e.file_type()?;
        if t.is_dir() {
            walk(&e.path(), out)?;
        } else if t.is_file() && e.file_name() != MARKER {
            if let Ok(m) = e.metadata() {
                out.push((m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len(), e.path()));
            }
        }
    }
    Ok(())
}

pub fn usage(dir: &Path) -> u64 {
    let mut v = vec![];
    let _ = walk(dir, &mut v);
    v.iter().map(|f| f.1).sum()
}

/// 删到 `budget` 以下, 返回释放字节数。budget = 0 即清空。
pub fn trim(dir: &Path, budget: u64) -> io::Result<u64> {
    if !dir.join(MARKER).exists() {
        return Err(io::Error::other("不是 DevelopFilm 缓存目录"));
    }
    let mut v = vec![];
    walk(dir, &mut v)?;
    let mut total: u64 = v.iter().map(|f| f.1).sum();
    if total <= budget {
        return Ok(0);
    }
    // 一次多清 10%, 避免每写一张就触发一次扫描
    let goal = budget / 10 * 9;
    v.sort();
    let mut freed = 0;
    for (_, size, path) in v {
        if total <= goal {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total -= size;
            freed += size;
        }
    }
    Ok(freed)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lru_and_marker() {
        let d = std::env::temp_dir().join(format!("dfcache-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        prepare(&d).unwrap();
        for i in 0..10u64 {
            let p = d.join(format!("{i}"));
            fs::write(&p, vec![0; 1000]).unwrap();
            fs::File::open(&p).unwrap().set_modified(SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(i)).unwrap();
        }
        assert_eq!(usage(&d), 10_000);
        assert_eq!(trim(&d, 5_000).unwrap(), 6_000);
        assert!(!d.join("0").exists() && d.join("9").exists());
        trim(&d, 0).unwrap();
        assert_eq!(usage(&d), 0);
        fs::remove_file(d.join(MARKER)).unwrap();
        fs::write(d.join("user.txt"), "x").unwrap();
        assert!(trim(&d, 0).is_err() && prepare(&d).is_err() && d.join("user.txt").exists());
        fs::remove_dir_all(&d).unwrap();
    }
}
