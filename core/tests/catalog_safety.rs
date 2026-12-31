//! 失败时必须报错、不能悄悄丢数据: 备份
use dfcore::catalog::Catalog;
use serde_json::{Value, json};
use std::{path::PathBuf, sync::atomic::{AtomicU64, Ordering}};

struct Dir(PathBuf);
impl Drop for Dir { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
impl Dir {
    fn new() -> Dir {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let d = std::env::temp_dir().join(format!("dfsafe-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(&d).unwrap();
        Dir(d)
    }
}
fn call(c: &Catalog, r: Value) -> Value { c.call(&r.to_string()).unwrap_or_else(|e| panic!("{r}: {e}")) }

/// 应用开着时图库文件被移走: 备份必须失败。以前会在原处新建一个空图库, 再把它当成最新备份存下来
#[test]
fn backup_fails_when_library_is_gone() {
    let d = Dir::new();
    let (p, to) = (d.0.join("c.db"), d.0.join("b.db"));
    let c = Catalog::open(&p).unwrap();
    call(&c, json!({"op":"import","items":[{"path":"/p/1.jpg","name":"1.jpg"}]}));
    for t in ["", "-wal", "-shm"] { let _ = std::fs::rename(d.0.join(format!("c.db{t}")), d.0.join(format!("moved.db{t}"))); }
    assert!(c.call(&json!({"op":"choose","ids":[1]}).to_string()).is_err());
    assert!(!p.exists(), "自动选图不能新建图库文件");
    let e = c.call(&json!({"op":"backup","to":to}).to_string()).expect_err("图库文件不在, 备份应报错");
    assert!(e.contains("找不到") && !e.starts_with("图库数据库文件损坏"), "{e}");
    assert!(!to.exists() && !p.exists());
}
