//! 失败时必须报错、不能悄悄丢数据: 备份、重新定位、抢救
use dfcore::catalog::{Catalog, salvage};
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

/// 新位置其实是图库里另一张照片的文件, 只是大小写不同: 不能让两条记录指向同一个文件, 否则删一张会带走另一张
#[test]
fn relocate_never_shares_a_file_with_another_photo() {
    let d = Dir::new();
    let file = d.0.join("Trip/a.jpg");
    std::fs::create_dir(d.0.join("Trip")).unwrap();
    std::fs::write(&file, "x").unwrap();
    let other = d.0.join("trip/a.jpg");
    if !other.exists() { return } // 磁盘区分大小写, 不会有这个问题
    let c = Catalog::open(&d.0.join("c.db")).unwrap();
    call(&c, json!({"op":"import","items":[{"path":file,"name":"a.jpg"},{"path":"/gone/a.jpg","name":"a.jpg"}]}));
    assert_eq!(call(&c, json!({"op":"relocate","items":[{"id":2,"path":other,"name":"a.jpg"}]})), 0);
    assert_eq!(call(&c, json!({"op":"detail","id":2}))["path"], "/gone/a.jpg");
}

/// 编辑内容里混进了乱码: 抢救时清掉这份编辑, 但必须算进「没能读出」, 不能说成没有丢失
#[test]
fn salvage_counts_garbled_edits() {
    let d = Dir::new();
    let (p, to) = (d.0.join("b.db"), d.0.join("new.db"));
    let c = Catalog::open(&d.0.join("c.db")).unwrap();
    call(&c, json!({"op":"import","items":(1..=9).map(|i| json!({"path":format!("/p/{i}.jpg"),"name":"x"})).collect::<Vec<_>>()}));
    for i in 1..=9 { call(&c, json!({"op":"save_edit","ids":[i],"edit":json!({"note":format!("mark-{i}")}).to_string()})); }
    call(&c, json!({"op":"backup","to":p}));
    let mut b = std::fs::read(&p).unwrap();
    let at = b.windows(6).position(|w| w == b"mark-5").unwrap();
    b[at..at + 6].fill(0xff);
    std::fs::write(&p, b).unwrap();
    let r = salvage(&p, &to).unwrap();
    assert_eq!((&r["assets"], &r["edits"]), (&json!(9), &json!(1)), "{r}");
    let new = Catalog::open(&to).unwrap();
    assert_eq!(call(&new, json!({"op":"edit","id":5})), Value::Null);
    assert_eq!(call(&new, json!({"op":"edit","id":6})), json!(r#"{"note":"mark-6"}"#));
}
