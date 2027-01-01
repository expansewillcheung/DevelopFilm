//! 图库数据库 (SQLite, WAL)。
//!
//! 写连接与读连接分离: 后台导入/分析写入时, 界面滚动与筛选不会被锁住。
//! 网格查询只返回定长的 `Cell`, 十万张照片一次查询约 3 MB, 不做 JSON 编解码。
use crate::cull::{self, FaceInfo, Metrics, Shot};
use rusqlite::{Connection, OptionalExtension, params, params_from_iter, types::Value as Sql};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::{HashMap, HashSet}, path::Path, sync::Mutex};

mod pick;

type R<T> = rusqlite::Result<T>;

/// 与 include/dfcore.h 的 DFCell 一致。
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Cell {
    pub id: i64,
    pub taken: f64,
    pub group: i64,
    pub width: u32,
    pub height: u32,
    pub issues: u32,
    pub score: f32,
    pub rating: u8,
    pub flag: i8,
    pub suggestion: i8,
    /// 1 raw, 2 已编辑, 4 收藏, 8 已分析, 16 有同名 JPEG/HEIF
    pub bits: u8,
    /// 编辑版本号, 用作缩略图缓存键
    pub version: u32,
}

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS assets(
  id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, name TEXT NOT NULL, size INTEGER, mtime REAL,
  taken REAL NOT NULL, width INTEGER, height INTEGER, camera TEXT, lens TEXT, iso REAL, aperture REAL, shutter REAL, focal REAL,
  raw INTEGER NOT NULL DEFAULT 0, batch INTEGER NOT NULL, rating INTEGER NOT NULL DEFAULT 0, flag INTEGER NOT NULL DEFAULT 0,
  favorite INTEGER NOT NULL DEFAULT 0, trashed INTEGER NOT NULL DEFAULT 0, edit TEXT, version INTEGER NOT NULL DEFAULT 0,
  analyzed INTEGER NOT NULL DEFAULT 0, score REAL NOT NULL DEFAULT 0, issues INTEGER NOT NULL DEFAULT 0,
  suggestion INTEGER NOT NULL DEFAULT 0, grp INTEGER NOT NULL DEFAULT 0, metrics TEXT);
CREATE INDEX IF NOT EXISTS i_taken ON assets(trashed, taken DESC, id DESC);
CREATE INDEX IF NOT EXISTS i_batch ON assets(batch);
CREATE INDEX IF NOT EXISTS i_todo ON assets(id) WHERE analyzed = 0;
CREATE TABLE IF NOT EXISTS prints(asset INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE, v BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS people(id INTEGER PRIMARY KEY, name TEXT);
CREATE TABLE IF NOT EXISTS faces(id INTEGER PRIMARY KEY, asset INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  x REAL, y REAL, w REAL, h REAL, quality REAL, eyes REAL, gaze REAL, sharp REAL,
  person INTEGER REFERENCES people(id) ON DELETE SET NULL, v BLOB);
CREATE INDEX IF NOT EXISTS i_face_asset ON faces(asset);
CREATE INDEX IF NOT EXISTS i_face_person ON faces(person, asset);
CREATE TABLE IF NOT EXISTS tags(asset INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE, tag TEXT NOT NULL, conf REAL, PRIMARY KEY(tag, asset)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS i_tag_asset ON tags(asset);
CREATE TABLE IF NOT EXISTS albums(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS album_assets(album INTEGER NOT NULL REFERENCES albums(id) ON DELETE CASCADE, asset INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE, PRIMARY KEY(album, asset)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS i_aa ON album_assets(asset);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER NOT NULL) WITHOUT ROWID;
INSERT OR IGNORE INTO meta VALUES('last_id', 0);
INSERT OR IGNORE INTO meta VALUES('last_person', 0), ('last_face', 0);
CREATE TRIGGER IF NOT EXISTS t_keep_person AFTER DELETE ON people BEGIN UPDATE meta SET v=max(v,old.id) WHERE k='last_person'; END;
CREATE TRIGGER IF NOT EXISTS t_keep_face AFTER DELETE ON faces BEGIN UPDATE meta SET v=max(v,old.id) WHERE k='last_face'; END;
CREATE TRIGGER IF NOT EXISTS t_keep_id AFTER DELETE ON assets BEGIN UPDATE meta SET v=max(v,old.id) WHERE k='last_id'; END;
";

/// 去掉扩展名的小写路径: 同目录同名的 RAW 与 JPEG 视为一对
fn stem(path: &str) -> String {
    let cut = path.rfind('/').map_or(0, |i| i + 1);
    let end = path[cut..].rfind('.').filter(|&i| i > 0).map_or(path.len(), |i| cut + i);
    path[..end].to_lowercase()
}

/// 当前的 user_version。在 migrate 里增加一级时必须同时改这里, 否则升级后的图库会打不开
const VERSION: i64 = 3;

/// 编号永不复用: 撤销记录里留着人物编号, 复用会把脸归给后来的另一个人
const NEW_PERSON: &str = "INSERT INTO people(name,id) VALUES(?,1+max(coalesce((SELECT max(id) FROM people),0),(SELECT v FROM meta WHERE k='last_person')))";

/// 图库里已有的同一个文件, 只是路径大小写不同 (macOS 磁盘通常不分大小写)
fn known_by_other_case(c: &Connection, path: &str) -> R<Option<i64>> {
    use std::os::unix::fs::MetadataExt;
    let id = |p: &str| std::fs::metadata(p).ok().map(|m| (m.dev(), m.ino()));
    let lower = path.to_lowercase();
    let near: Vec<(i64, String)> = c.prepare_cached("SELECT id,path FROM assets WHERE stem=?1 AND path<>?2")?.query_map([stem(path).as_str(), path], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<R<_>>()?;
    Ok(near.into_iter().find(|(_, p)| p.to_lowercase() == lower && id(p).is_some() && id(p) == id(path)).map(|n| n.0))
}

/// 同目录同名、却明显不是同一次拍摄的 JPEG 与 RAW (旧版复制导入会把不同相机的 DSC_0001 凑到一起) 不算一对:
/// 否则 JPEG 会被隐藏, 删除 RAW 时还会被一起删掉。机型或时间缺失时不下结论, 仍按文件名配对。
fn split_strangers(c: &Connection) -> R<()> {
    c.execute(
        "UPDATE assets AS a SET stem=a.stem||'#'||a.id WHERE a.raw=0 AND a.camera IS NOT NULL
            AND EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1)
            AND NOT EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND (r.camera IS NULL OR (r.camera=a.camera AND abs(r.taken-a.taken)<=2)))",
        [],
    )?;
    Ok(())
}

/// 按 user_version 逐级升级旧图库
fn migrate(c: &mut Connection) -> R<()> {
    let v: i64 = c.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if v > VERSION {
        return Err(refuse("这个图库由更新版本的 DevelopFilm 使用过, 请升级应用后再打开"));
    }
    if v < 2 {
        let tx = c.transaction()?;
        tx.execute_batch("ALTER TABLE assets ADD COLUMN stem TEXT;")?;
        let rows: Vec<(i64, String)> = tx.prepare("SELECT id,path FROM assets")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<R<_>>()?;
        {
            let mut up = tx.prepare("UPDATE assets SET stem=? WHERE id=?")?;
            for (id, p) in rows {
                up.execute(params![stem(&p), id])?;
            }
        }
        tx.execute_batch("CREATE INDEX i_stem ON assets(stem, raw, trashed); PRAGMA user_version = 2;")?;
        tx.commit()?;
    }
    if v < 3 {
        let tx = c.transaction()?;
        // faces.fixed: 用户逐张指定过归属; people.pinned: 用户合并或指定过的未命名人物, 自动分组不得拆散
        // 旧版把读不到的照片记成「已分析、0 分」, 会被建议淘汰: 改为等待重试
        tx.execute_batch("ALTER TABLE faces ADD COLUMN fixed INTEGER NOT NULL DEFAULT 0; ALTER TABLE people ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
            UPDATE assets SET analyzed=3,suggestion=0,grp=0,issues=0 WHERE analyzed=1 AND metrics IS NULL; PRAGMA user_version = 3;")?;
        split_strangers(&tx)?;
        tx.commit()?;
    }
    Ok(())
}

// ---- 人物 ----

/// 人物功能新增的列, 未改 user_version, 可并入下一次升级。
/// faces.model: 特征来自哪个嵌入模型 (0 = 系统特征, -1 = 模型没能载入)。不同模型的特征与阈值都不能混用
fn people_columns(c: &Connection) -> R<()> {
    if !c.prepare("SELECT 1 FROM pragma_table_info('faces') WHERE name='model'")?.exists([])? {
        c.execute_batch("ALTER TABLE faces ADD COLUMN model INTEGER NOT NULL DEFAULT 0;")?;
    }
    c.execute_batch("CREATE INDEX IF NOT EXISTS i_face_model ON faces(model, asset);")
}

/// 旧版在部分系统上拿到的五官全部重合在一点, 睁眼一律记成 0 而被建议淘汰: 这些照片重新分析一次。
/// 用 meta 记下已处理, 不占用 user_version。从更早的备份恢复或抢救出来的图库会再处理一遍
fn recheck_eyes(c: &Connection) -> R<()> {
    if !c.prepare("SELECT 1 FROM meta WHERE k='landmarks'")?.exists([])? {
        c.execute_batch(&format!("BEGIN IMMEDIATE;
            UPDATE assets SET analyzed=0,suggestion=0,issues=issues&~{} WHERE analyzed=1 AND id IN (SELECT asset FROM faces WHERE eyes=0);
            INSERT INTO meta VALUES('landmarks',3); COMMIT;", cull::issue::EYES_CLOSED))?;
    }
    Ok(())
}

fn fail(text: &str) -> rusqlite::Error {
    rusqlite::Error::ToSqlConversionFailure(text.into())
}
fn need_person(c: &Connection, id: i64) -> R<()> {
    if c.prepare_cached("SELECT 1 FROM people WHERE id=?")?.exists([id])? { Ok(()) } else { Err(fail("这个人物已不存在, 可能刚被合并或重新分组")) }
}

/// 叫这个名字的人物。旧图库里可能已有两个同名的, 先选界面上看得到的那位, 否则照片会归到看不见的人名下
fn named(c: &Connection, name: &str, except: Option<i64>) -> R<Option<i64>> {
    c.prepare_cached("SELECT id FROM people p WHERE name=?1 AND id IS NOT ?2 ORDER BY EXISTS(SELECT 1 FROM faces f JOIN assets a ON a.id=f.asset WHERE f.person=p.id AND a.trashed=0) DESC,id LIMIT 1")?
        .query_row(params![name, except], |r| r.get(0)).optional()
}

/// 人物操作之前的样子, 供撤销。界面原样保管, 不解读
#[derive(Serialize, Deserialize)]
struct Before { people: Vec<KeptPerson>, faces: Vec<KeptFace> }
#[derive(Serialize, Deserialize)]
struct KeptPerson { id: i64, exists: bool, name: Option<String>, pinned: bool }
/// 同时记下位置: 重新分析会换掉脸的编号
#[derive(Serialize, Deserialize)]
struct KeptFace { id: i64, asset: i64, rect: [f32; 4], person: Option<i64>, fixed: bool }

/// new: 这次操作刚建的人物, 操作前还不存在
fn before(c: &Connection, people: &[i64], faces: &[i64], new: Option<i64>) -> R<Value> {
    let faces: Vec<KeptFace> = c
        .prepare_cached(&format!("SELECT id,asset,x,y,w,h,person,fixed FROM faces WHERE id {IN_IDS}"))?
        .query_map([ids_json(faces)], |r| Ok(KeptFace { id: r.get(0)?, asset: r.get(1)?, rect: [r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?], person: r.get(6)?, fixed: r.get(7)? }))?
        .collect::<R<_>>()?;
    let ids: std::collections::BTreeSet<i64> = people.iter().copied().chain(faces.iter().filter_map(|f| f.person)).collect();
    let mut get = c.prepare_cached("SELECT name,pinned FROM people WHERE id=?")?;
    let people = ids
        .into_iter()
        .map(|id| {
            let p = if new == Some(id) { None } else { get.query_row([id], |r| Ok((r.get(0)?, r.get(1)?))).optional()? };
            let exists = p.is_some();
            let (name, pinned) = p.unwrap_or_default();
            Ok(KeptPerson { id, exists, name, pinned })
        })
        .collect::<R<_>>()?;
    Ok(json!(serde_json::to_string(&Before { people, faces }).unwrap()))
}

/// 回到 b 记下的样子, 返回此刻的样子供重做
fn restore(c: &Connection, b: &Before) -> R<Value> {
    let mut at = c.prepare_cached("SELECT id,x,y,w,h FROM faces WHERE asset=?")?;
    let mut used = HashSet::new();
    let mut found: Vec<(i64, &KeptFace)> = vec![];
    for k in &b.faces {
        let now: Vec<(i64, [f32; 4])> = at.query_map([k.asset], |r| Ok((r.get(0)?, [r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?])))?.collect::<R<_>>()?;
        let near = || now.iter().filter(|f| !used.contains(&f.0)).map(|f| (cull::overlap(&f.1, &k.rect), f.0)).filter(|n| n.0 >= 0.3).max_by(|a, b| a.0.total_cmp(&b.0)).map(|n| n.1);
        if let Some(id) = now.iter().map(|f| f.0).find(|id| *id == k.id).or_else(near) {
            used.insert(id);
            found.push((id, k));
        }
    }
    let back = before(c, &b.people.iter().map(|p| p.id).collect::<Vec<_>>(), &found.iter().map(|f| f.0).collect::<Vec<_>>(), None)?;
    for p in b.people.iter().filter(|p| p.exists) {
        c.prepare_cached("INSERT INTO people(id,name,pinned) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,pinned=excluded.pinned")?.execute(params![p.id, p.name, p.pinned])?;
    }
    for (id, k) in found {
        c.prepare_cached("UPDATE faces SET person=?2,fixed=?3 WHERE id=?1")?.execute(params![id, k.person, k.fixed])?;
    }
    for p in b.people.iter().filter(|p| !p.exists) {
        c.prepare_cached("DELETE FROM people WHERE id=?1 AND NOT EXISTS(SELECT 1 FROM faces WHERE person=?1)")?.execute([p.id])?;
    }
    Ok(back)
}

fn merge(c: &Connection, from: i64, into: i64) -> R<Value> {
    need_person(c, from)?;
    need_person(c, into)?;
    let faces: Vec<i64> = c.prepare_cached("SELECT id FROM faces WHERE person=?")?.query_map([from], |r| r.get(0))?.collect::<R<_>>()?;
    let back = before(c, &[from, into], &faces, None)?;
    if from != into {
        c.execute("UPDATE faces SET person=?2 WHERE person=?1", [from, into])?;
        c.execute("UPDATE people SET name=coalesce(name,(SELECT name FROM people WHERE id=?1)),pinned=1 WHERE id=?2", [from, into])?;
        c.execute("DELETE FROM people WHERE id=?", [from])?;
    }
    Ok(back)
}

/// 参与分组的一张脸
struct Grouped { id: i64, v: Vec<f32>, quality: f32, label: usize }

/// 分组前半: 读出特征并聚类。脸多时要算好几秒, 只在读取时占用连接, 不挡住评分与浏览
fn group(c: &Mutex<Connection>, threshold: f32, model: i64) -> R<Vec<Grouped>> {
    let mut all: Vec<Grouped> = c
        .lock()
        .unwrap()
        .prepare_cached("SELECT id,v,quality FROM faces WHERE v IS NOT NULL AND model=? AND NOT (fixed=1 AND person IS NULL)")?
        .query_map([model], |r| Ok(Grouped { id: r.get(0)?, v: unblob(&r.get::<_, Vec<u8>>(1)?), quality: r.get(2)?, label: 0 }))?
        .collect::<R<_>>()?;
    label(&mut all, threshold, 0);
    Ok(all)
}
/// 聚类并写入从 first 起的类别号
fn label(faces: &mut [Grouped], threshold: f32, first: usize) {
    let emb: Vec<_> = faces.iter_mut().map(|f| std::mem::take(&mut f.v)).collect();
    let q: Vec<_> = faces.iter().map(|f| f.quality).collect();
    let l = cull::cluster(&emb, &q, threshold);
    for ((f, v), l) in faces.iter_mut().zip(emb).zip(l) {
        (f.v, f.label) = (v, first + l);
    }
}
fn centers<'a, K: std::hash::Hash + Eq>(faces: impl Iterator<Item = (K, &'a Vec<f32>)>) -> HashMap<K, Vec<f32>> {
    let mut m: HashMap<K, Vec<f32>> = HashMap::new();
    for (k, v) in faces {
        m.entry(k).or_insert_with(|| vec![0.0; v.len()]).iter_mut().zip(v).for_each(|(a, b)| *a += b);
    }
    m.values_mut().for_each(|v| cull::normalize(v));
    m
}

/// 分组后半: 把聚类结果落到人物上。计算期间用户可能改过归属, 一律以此刻库里的为准; 新增的脸留到下次
fn regroup(c: &Connection, mut faces: Vec<Grouped>, threshold: f32) -> R<Value> {
    struct Now { asset: i64, person: Option<i64>, named: bool, fixed: bool }
    let now: HashMap<i64, Now> = c
        .prepare_cached("SELECT f.id,f.asset,f.person,p.name IS NOT NULL OR p.pinned IS 1,f.fixed FROM faces f LEFT JOIN people p ON p.id=f.person")?
        .query_map([], |r| Ok((r.get(0)?, Now { asset: r.get(1)?, person: r.get(2)?, named: r.get(3)?, fixed: r.get(4)? })))?
        .collect::<R<_>>()?;
    faces.retain(|f| now.get(&f.id).is_some_and(|n| !(n.fixed && n.person.is_none())));
    // 已命名或手动合并的人物继承到新类, 重新聚类不丢名字。同类里有两位时, 每张脸归更像的那位, 不按人多少一边倒。
    // 逐张改过的脸不算: 它本来就与周围不同, 否则会把整组都带过去
    let mut known: HashMap<usize, Vec<(i64, Vec<f32>)>> = HashMap::new();
    let sure = faces.iter().filter(|f| now[&f.id].named && !now[&f.id].fixed);
    for ((l, p), v) in centers(sure.map(|f| ((f.label, now[&f.id].person.unwrap()), &f.v))) {
        known.entry(l).or_default().push((p, v));
    }
    let mut middle = centers(faces.iter().map(|f| (f.label, &f.v)));
    let mut next = faces.iter().map(|f| f.label + 1).max().unwrap_or(0);
    faces.retain(|f| !now[&f.id].named && !now[&f.id].fixed); // 用户确认过的归属不动

    // 一张照片里的两张脸通常是两个人: 每人只留最像的一张, 多出来的另行分组
    let mut taken: HashSet<(i64, i64)> = now.values().filter(|n| n.named || n.fixed).filter_map(|n| Some((n.asset, n.person?))).collect();
    let (hits, mut rest): (Vec<_>, Vec<_>) = faces.into_iter().partition(|f| known.contains_key(&f.label));
    let mut hits: Vec<(f32, i64, Grouped)> = hits
        .into_iter()
        .map(|f| {
            let (s, p) = known[&f.label].iter().map(|(p, v)| (cull::cosine(v, &f.v), *p)).max_by(|a, b| a.0.total_cmp(&b.0).then(b.1.cmp(&a.1))).unwrap();
            (s, p, f)
        })
        .collect();
    hits.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.2.id.cmp(&b.2.id)));
    let (mut target, mut extra, mut settled): (Vec<(i64, i64)>, Vec<Grouped>, Vec<(i64, usize)>) = Default::default();
    for (_, p, f) in hits {
        if taken.insert((now[&f.id].asset, p)) { target.push((f.id, p)) } else { extra.push(f) }
    }
    loop {
        let mut ranked: Vec<(f32, Grouped)> = rest.drain(..).map(|f| (cull::cosine(&middle[&f.label], &f.v), f)).collect();
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.id.cmp(&b.1.id)));
        let mut seen = HashSet::new();
        for (_, f) in ranked {
            if seen.insert((now[&f.id].asset, f.label)) { settled.push((f.id, f.label)) } else { extra.push(f) }
        }
        if extra.is_empty() {
            break;
        }
        label(&mut extra, threshold, next);
        next += extra.len();
        middle = centers(extra.iter().map(|f| (f.label, &f.v)));
        rest.append(&mut extra);
    }

    // 未命名人物也尽量沿用原编号: 正打开着的人物页不会因重新分组变空
    let mut old: HashMap<(usize, i64), usize> = HashMap::new();
    for (id, l) in &settled {
        if let Some(p) = now[id].person {
            *old.entry((*l, p)).or_default() += 1;
        }
    }
    let mut old: Vec<_> = old.into_iter().collect();
    old.sort_by_key(|((l, p), n)| (std::cmp::Reverse(*n), *p, *l));
    let (mut used, mut person) = (HashSet::new(), HashMap::new());
    for ((l, p), _) in old {
        if !person.contains_key(&l) && used.insert(p) {
            person.insert(l, p);
        }
    }
    settled.sort_unstable();
    for (id, l) in settled {
        let p = match person.get(&l) {
            Some(p) => *p,
            None => {
                c.prepare_cached(NEW_PERSON)?.execute([None::<String>])?;
                let p = c.last_insert_rowid();
                person.insert(l, p);
                p
            }
        };
        target.push((id, p));
    }
    let mut up = c.prepare_cached("UPDATE faces SET person=?2 WHERE id=?1")?;
    for (id, p) in &target {
        if now[id].person != Some(*p) {
            up.execute([id, p])?;
        }
    }
    c.execute("DELETE FROM people WHERE name IS NULL AND id NOT IN (SELECT person FROM faces WHERE person IS NOT NULL)", [])?;
    Ok(json!(target.iter().map(|t| t.1).collect::<HashSet<_>>().len()))
}

/// assets.analyzed 的取值: 0 等待分析, 1 已分析
const SKIPPED: i64 = 2; // 文件损坏或曾导致崩溃, 只在用户要求时重试
const UNREACHABLE: i64 = 3; // 原文件暂时读不到, 之后自动重试

/// 条件「有同名 RAW 的 JPEG/HEIF」
const HIDDEN_TWIN: &str = "(a.raw=0 AND EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=a.trashed))";

/// 相簿、人物、批次里: 只有同名 RAW 也在同一范围时才隐藏 JPEG, 否则这张照片会两头都看不到
fn hidden_twin_in(scope: &str) -> Option<String> {
    let member = match scope {
        // +r.id: 按文件名找同名 RAW 再看在不在范围里; 不加时 SQLite 会对每张 JPEG 把整个相簿试一遍
        "album" => "+r.id IN (SELECT asset FROM album_assets WHERE album=?)",
        "person" => "+r.id IN (SELECT asset FROM faces WHERE person=?)",
        "batch" => "r.batch=?",
        _ => return None,
    };
    Some(format!("(a.raw=0 AND EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=a.trashed AND {member}))"))
}

/// 名字里含有搜索词 (第一个参数) 或译名对得上 (第二个参数, JSON 数组) 的主题。
/// 逐个跳到下一个不同的标签, 只比较几百个标签名, 不必把每张照片的每个标签都比一遍
const MATCHING_TAGS: &str = "WITH RECURSIVE d(x) AS (SELECT min(tag) FROM tags UNION ALL SELECT (SELECT min(tag) FROM tags WHERE tag>x) FROM d WHERE x IS NOT NULL) \
    SELECT x FROM d WHERE x LIKE ? ESCAPE '\\' UNION SELECT value FROM json_each(?)";

/// 合并显示时, 对 RAW 的操作同时作用于被隐藏的同名文件。
/// 只有两者同在图库或同在废纸篓时才算一对: 删除废纸篓里的 RAW 不能带走图库里的 JPEG
fn with_twins(c: &Connection, ids: Vec<i64>, pairs: bool) -> R<Vec<i64>> {
    if !pairs {
        return Ok(ids);
    }
    c.prepare_cached("SELECT value FROM json_each(?1) UNION SELECT b.id FROM assets a JOIN assets b ON b.stem=a.stem AND b.raw=0 AND b.trashed=a.trashed WHERE a.raw=1 AND a.id IN (SELECT value FROM json_each(?1))")?
        .query_map([ids_json(&ids)], |r| r.get(0))?
        .collect()
}

pub struct Catalog {
    write: Mutex<Connection>,
    read: Mutex<Connection>,
    /// 侧栏的统计 (人物、相簿、主题、计数) 单独用一个连接, 网格与单张查询不必排在它们后面
    side: Mutex<Connection>,
    path: std::path::PathBuf,
}

#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Filter {
    /// all favorites picks rejects unreviewed edited trash album person batch group
    pub scope: String,
    pub id: i64,
    pub text: String,
    /// 搜索词 → 译名里含有它的主题标识符。标签按英文存, 译名只在界面一侧有
    pub tag_words: std::collections::HashMap<String, Vec<String>>,
    pub min_rating: u8,
    pub tag: String,
    /// raw / other / 空
    pub kind: String,
    /// 只看含任一问题位的照片
    pub issues: u32,
    /// AI 建议: 1 选中, -1 淘汰, 0 不限。已手动标记的不算
    pub suggestion: i8,
    /// 每组连拍只留最好的一张
    pub best: bool,
    /// taken / score / name / added
    pub sort: String,
    pub ascending: bool,
    /// 有同名 RAW 时不单独显示 JPEG/HEIF
    pub pairs: bool,
}

#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Item {
    path: String,
    name: String,
    size: i64,
    mtime: f64,
    taken: f64,
    width: u32,
    height: u32,
    camera: Option<String>,
    lens: Option<String>,
    iso: Option<f64>,
    aperture: Option<f64>,
    shutter: Option<f64>,
    focal: Option<f64>,
    raw: bool,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Op {
    Import { items: Vec<Item> },
    Detail { id: i64 },
    Mark { ids: Vec<i64>, rating: Option<u8>, flag: Option<i8>, favorite: Option<bool>, trashed: Option<bool>, #[serde(default)] pairs: bool },
    SaveEdit { ids: Vec<i64>, edit: Option<String> },
    /// 用到这个 LUT 的照片版本号加一, 编辑不变
    LutReplaced { name: String },
    Edit { id: i64 },
    Pending { limit: u32 },
    SaveAnalysis { id: i64, metrics: Metrics, faces: Vec<FaceInfo>, tags: Vec<(String, f32)>, print: String, #[serde(default)] model: i64 },
    /// 分析失败也要标记, 否则会无限重试。missing: 原文件暂时读不到, 读得到后由 Requeue 重来
    SkipAnalysis { id: i64, #[serde(default)] missing: bool },
    /// 曾经读不到原文件的照片
    Unreachable,
    Requeue { ids: Vec<i64> },
    ResetAnalysis,
    Judge { strictness: f32 },
    AcceptSuggestions { ids: Vec<i64> },
    /// 自动选图: 只给出结果与理由, 不写库
    Choose(pick::Request),
    ApplyPicks(pick::Apply),
    UndoPicks(pick::Applied),
    /// model: 当前嵌入模型。其他模型留下的脸保持原样, 等重新分析
    Cluster { threshold: f32, #[serde(default)] model: i64 },
    /// 有多少张照片的脸不是用当前模型分析的
    StaleFaces { model: i64 },
    People { #[serde(default)] pairs: bool },
    /// 以下几项都返回操作前的状态, 交给 RestorePeople 即撤销。改成已有的姓名 = 合并到那个人
    RenamePerson { id: i64, name: String },
    MergePeople { from: i64, into: i64 },
    /// 指定这些脸是谁。person 与 name 都为空 = 不属于任何人物
    AssignFaces { faces: Vec<i64>, person: Option<i64>, name: Option<String> },
    /// 这些照片里的脸不是此人
    RemoveFromPerson { id: i64, ids: Vec<i64>, #[serde(default)] pairs: bool },
    /// 返回恢复前的状态, 供重做
    RestorePeople { state: String },
    Albums { #[serde(default)] pairs: bool },
    CreateAlbum { name: String },
    RenameAlbum { id: i64, name: String },
    DeleteAlbum { id: i64 },
    AddToAlbum { id: i64, ids: Vec<i64> },
    RemoveFromAlbum { id: i64, ids: Vec<i64>, #[serde(default)] pairs: bool },
    Tags { limit: u32 },
    /// 连同被隐藏的同名 JPEG/HEIF 一起返回
    Twins { ids: Vec<i64> },
    Counts { #[serde(default)] pairs: bool },
    /// 只删除图库记录, 返回路径; 是否移动原文件到废纸篓由界面决定
    Remove { ids: Vec<i64> },
    Compact,
    /// 生成一份完整一致的副本; 源库有损坏时会失败, 不会产生坏备份
    Backup { to: String },
    /// 逐页检查数据库文件是否完好。返回 null 或问题描述
    Check,
    /// 全部照片的位置, 供查找移动过的文件
    Paths,
    Relocate { items: Vec<Moved> },
}

#[derive(Deserialize)]
struct Moved { id: i64, path: String, name: String }

fn floats(b64: &str) -> Vec<f32> {
    let mut out = Vec::with_capacity(b64.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0);
    for c in b64.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => continue,
        };
        acc = acc << 6 | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    unblob(&out)
}
fn blob(v: &[f32]) -> Vec<u8> {
    v.iter().flat_map(|f| f.to_le_bytes()).collect()
}
fn unblob(b: &[u8]) -> Vec<f32> {
    b.chunks_exact(4).map(|c| f32::from_le_bytes(c.try_into().unwrap())).map(|v| if v.is_finite() { v } else { 0.0 }).collect()
}
/// 用 json_each 传 id 列表: 语句可缓存, 也没有变量个数上限
fn ids_json(ids: &[i64]) -> String {
    serde_json::to_string(ids).unwrap()
}
const IN_IDS: &str = "IN (SELECT value FROM json_each(?1))";

fn refuse(why: &str) -> rusqlite::Error {
    rusqlite::Error::ToSqlConversionFailure(why.into())
}

/// 给用户看的出错原因。损坏时一定以「图库数据库文件损坏」开头: 界面据此决定是否恢复。
/// 按错误码区分, 不看英文文字: 磁盘满、没权限、被占用等都不是损坏, 绝不能因此换掉图库
pub fn explain(e: &rusqlite::Error) -> String {
    use rusqlite::ErrorCode::*;
    let why = match e.sqlite_error().map(|e| e.code) {
        Some(DatabaseCorrupt | NotADatabase) => "图库数据库文件损坏, 请退出并重新打开 DevelopFilm, 会自动检查并恢复",
        Some(DiskFull) => "磁盘空间不足",
        Some(SystemIoFailure) => "读写磁盘出错",
        Some(ReadOnly | PermissionDenied) => "没有写入图库文件夹的权限",
        Some(DatabaseBusy | DatabaseLocked) => "图库正被另一个程序使用",
        _ => return format!("数据库错误: {e}"),
    };
    format!("{why} ({e})")
}

/// 先写到 to.part, 检查完好并落盘后才改成正式名字: 中途断电或磁盘满都不会留下看似正常的坏备份
fn backup(from: &Path, to: &str) -> R<()> {
    let io = |e: std::io::Error| rusqlite::Error::ToSqlConversionFailure(Box::new(e));
    let part = format!("{to}.part");
    let _ = std::fs::remove_file(&part);
    let run = || -> R<()> {
        // 用独立连接, 备份期间不挡住界面查询与写入
        reconnect(from)?.execute("VACUUM INTO ?", [&part])?;
        let m: String = Connection::open(&part)?.query_row("PRAGMA quick_check(1)", [], |r| r.get(0))?;
        if m != "ok" {
            return Err(refuse(&format!("备份写出后检查没有通过, 已放弃这一份: {m}")));
        }
        std::fs::File::open(&part).and_then(|f| f.sync_all()).map_err(io)?;
        std::fs::rename(&part, to).map_err(io)?;
        if let Some(d) = Path::new(to).parent() {
            let _ = std::fs::File::open(d).and_then(|d| d.sync_all()); // 改名本身也要落盘; 个别文件系统不支持
        }
        Ok(())
    };
    // 失败时不留下半份文件: 每小时重试一次, 会越积越多
    run().inspect_err(|_| { let _ = std::fs::remove_file(&part); })
}

/// 没有完好的备份时, 从损坏的图库逐表抢救还能读出的记录, 写成一个新图库。源文件只读打开, 不改动。
/// 返回 {assets: 完整读出的照片, bare: 只找回位置的照片, edits: 编辑参数坏了的照片, people: 丢了姓名的人物, albums: 丢了名字的相簿}
pub fn salvage(from: &Path, to: &Path) -> R<Value> {
    let src = Connection::open_with_flags(from, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    src.busy_timeout(std::time::Duration::from_secs(10))?;
    // 文件被截短时 SQLite 默认整个拒绝读; 打开这一项后仍可读剩下的部分 (连接是只读的, 不会真去改表结构)
    // macOS 默认的防护模式会忽略它, 所以先关掉
    src.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_DEFENSIVE, false)?;
    src.execute_batch("PRAGMA writable_schema=ON;")?;
    let mut dst = Connection::open(to)?;
    dst.execute_batch("PRAGMA foreign_keys=OFF;")?;
    // 原样照搬表结构与版本号, 旧图库随后按正常流程升级
    let version: i64 = src.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    let schema: Vec<(String, String, String)> =
        src.prepare("SELECT type,name,sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<R<_>>()?;
    let tx = dst.transaction()?;
    for (_, name, sql) in schema.iter().filter(|s| s.0 == "table") {
        tx.execute_batch(sql)?;
        copy_table(&src, &tx, name)?;
    }
    tidy(&tx)?;
    // 相簿成员关系在索引里还有完整的一份
    copy_ends(&src, &tx, "album_assets(asset,album)", 2, ["SELECT asset,album FROM album_assets INDEXED BY i_aa ORDER BY asset,album", "SELECT asset,album FROM album_assets INDEXED BY i_aa ORDER BY asset DESC,album DESC"])?;

    // 照片那一行读不出时, 索引里往往还有位置与时间: 按原编号补一行, 相簿与人物仍对得上, 只丢编辑与评分
    let mut found: std::collections::BTreeMap<i64, (Option<String>, f64, bool, bool)> = Default::default();
    ends(&src, ["SELECT id,path FROM assets INDEXED BY sqlite_autoindex_assets_1 ORDER BY path", "SELECT id,path FROM assets INDEXED BY sqlite_autoindex_assets_1 ORDER BY path DESC"],
        |r| { found.entry(r.get(0)?).or_default().0 = Some(r.get(1)?); Ok(()) })?;
    ends(&src, ["SELECT id,taken,trashed FROM assets INDEXED BY i_taken ORDER BY trashed,taken DESC,id DESC", "SELECT id,taken,trashed FROM assets INDEXED BY i_taken ORDER BY trashed DESC,taken,id"],
        |r| { let f = found.entry(r.get(0)?).or_default(); (f.1, f.2) = (r.get(1)?, r.get(2)?); Ok(()) })?;
    if version >= 2 {
        ends(&src, ["SELECT id,raw FROM assets INDEXED BY i_stem ORDER BY stem,raw,trashed", "SELECT id,raw FROM assets INDEXED BY i_stem ORDER BY stem DESC,raw DESC,trashed DESC"],
            |r| { found.entry(r.get(0)?).or_default().3 = r.get(1)?; Ok(()) })?;
    }
    let assets: i64 = tx.query_row("SELECT count(*) FROM assets", [], |r| r.get(0))?;
    let mut bare = 0;
    for (id, (path, taken, trashed, raw)) in found {
        let Some(path) = path else { continue };
        let name = path.rsplit('/').next().unwrap_or(&path);
        bare += tx.prepare_cached("INSERT OR IGNORE INTO assets(id,path,name,size,mtime,taken,width,height,raw,trashed,batch) VALUES(?,?,?,0,0,?,0,0,?,?,0)")?.execute(params![id, path, name, taken, raw, trashed])?;
        if version >= 2 {
            tx.prepare_cached("UPDATE assets SET stem=? WHERE id=? AND stem IS NULL")?.execute(params![stem(&path), id])?;
        }
    }
    let edits = tx.execute("UPDATE assets SET edit=NULL,version=version+1 WHERE edit IS NOT NULL AND NOT json_valid(edit)", [])?;
    // 人物或相簿的名字没了, 分组还在: 留下未命名的, 用户只需重新起名
    let people = tx.execute("INSERT INTO people(id) SELECT DISTINCT person FROM faces WHERE person IS NOT NULL AND person NOT IN (SELECT id FROM people)", [])?;
    let albums = tx.execute("INSERT INTO albums(id,name) SELECT DISTINCT album,'找回的相簿 '||album FROM album_assets WHERE album NOT IN (SELECT id FROM albums)", [])?;
    tx.execute_batch("DELETE FROM faces WHERE asset NOT IN (SELECT id FROM assets); DELETE FROM tags WHERE asset NOT IN (SELECT id FROM assets);
        DELETE FROM prints WHERE asset NOT IN (SELECT id FROM assets); DELETE FROM album_assets WHERE asset NOT IN (SELECT id FROM assets);")?;
    // 分析结果可以重算: 不完整的重新排队
    let mut lost: Vec<i64> = vec![];
    ends(&src, ["SELECT asset,id FROM faces INDEXED BY i_face_asset ORDER BY asset,id", "SELECT asset,id FROM faces INDEXED BY i_face_asset ORDER BY asset DESC,id DESC"], |r| {
        if !tx.prepare_cached("SELECT 1 FROM faces WHERE id=?")?.exists([r.get::<_, i64>(1)?])? { lost.push(r.get(0)?) }
        Ok(())
    })?;
    tx.execute(&format!("UPDATE assets SET analyzed=0 WHERE id {IN_IDS}"), [ids_json(&lost)])?;
    tx.execute("UPDATE assets SET analyzed=0,metrics=NULL WHERE analyzed=1 AND (metrics IS NULL OR NOT json_valid(metrics))", [])?;
    for (_, _, sql) in schema.iter().filter(|s| s.0 != "table") {
        tx.execute_batch(sql)?;
    }
    tx.execute_batch(&format!("PRAGMA user_version={version};"))?;
    tx.commit()?;
    Ok(json!({"assets": assets, "bare": bare, "edits": edits, "people": people, "albums": albums}))
}

/// 坏页里读出的数值可能离谱 (评分 -93、时间变成文字): 界面查询遇到一个就整个失败, 所以逐列归位
fn tidy(c: &Connection) -> R<()> {
    const U32: i64 = u32::MAX as i64;
    for (col, lo, hi) in [("rating", 0, 5), ("flag", -1, 1), ("suggestion", -1, 1), ("favorite", 0, 1), ("trashed", 0, 1), ("raw", 0, 1), ("analyzed", 0, 3), ("issues", 0, U32), ("version", 0, U32),
        ("width", 0, U32), ("height", 0, U32), ("size", 0, i64::MAX), ("grp", i64::MIN, i64::MAX), ("batch", 0, U32)] {
        c.execute(&format!("UPDATE assets SET {col}=0 WHERE typeof({col})<>'integer' OR {col} NOT BETWEEN {lo} AND {hi}"), [])?;
    }
    for col in ["taken", "score", "mtime"] {
        c.execute(&format!("UPDATE assets SET {col}=0 WHERE typeof({col}) NOT IN ('real','integer')"), [])?;
    }
    for (col, ok) in [("camera", "text"), ("lens", "text"), ("edit", "text"), ("metrics", "text"), ("iso", "real"), ("aperture", "real"), ("shutter", "real"), ("focal", "real")] {
        c.execute(&format!("UPDATE assets SET {col}=NULL WHERE typeof({col}) NOT IN ('{ok}','null')"), [])?;
    }
    c.execute_batch("DELETE FROM assets WHERE typeof(path)<>'text' OR typeof(name)<>'text'; DELETE FROM prints WHERE typeof(v)<>'blob'; DELETE FROM albums WHERE typeof(name)<>'text';
        UPDATE people SET name=NULL WHERE typeof(name) NOT IN ('text','null');
        DELETE FROM faces WHERE typeof(asset)<>'integer' OR typeof(v) NOT IN ('blob','null') OR typeof(person) NOT IN ('integer','null');")?;
    for col in ["x", "y", "w", "h", "quality", "eyes", "gaze", "sharp"] {
        c.execute(&format!("DELETE FROM faces WHERE typeof({col}) NOT IN ('real','integer')"), [])?;
    }
    Ok(())
}

/// 只有损坏才跳过; 磁盘读写出错等可能是暂时的, 必须中止, 否则会把读得到的数据当成丢了
fn skippable(e: rusqlite::Error) -> R<()> {
    use rusqlite::ErrorCode::*;
    match e.sqlite_error().map(|s| s.code) {
        // Unknown: 索引本身已不存在; None: 坏页里读出的类型或编码不对
        Some(DatabaseCorrupt | Unknown) | None => Ok(()),
        _ => Err(e),
    }
}

/// 坏页里的文字可能不是合法 UTF-8, 直接取会 panic。这一格记为空; 必填的列为空时整行不要
fn value(r: &rusqlite::Row, i: usize) -> R<Sql> {
    use rusqlite::types::ValueRef::*;
    Ok(match r.get_ref(i)? {
        Null => Sql::Null,
        Integer(v) => Sql::Integer(v),
        Real(v) => Sql::Real(v),
        Text(t) => match std::str::from_utf8(t) {
            Ok(t) => Sql::Text(t.into()),
            // 编辑内容不能直接记为空, 否则分不清是坏了还是没编辑过: 留个空文字, 由 salvage 计数后清掉
            Err(_) if r.as_ref().column_name(i)? == "edit" => Sql::Text(String::new()),
            Err(_) => Sql::Null,
        },
        Blob(b) => Sql::Blob(b.into()),
    })
}

fn copy_table(src: &Connection, dst: &Connection, t: &str) -> R<()> {
    let n = dst.prepare(&format!("SELECT * FROM \"{t}\""))?.column_count();
    let Ok(mut q) = src.prepare(&format!("SELECT rowid,* FROM \"{t}\" WHERE rowid>? ORDER BY rowid")) else {
        // WITHOUT ROWID 的表没有连续编号可跳, 从两头各读到坏处为止
        let key: Vec<String> = dst.prepare("SELECT name FROM pragma_table_info(?) WHERE pk>0 ORDER BY pk")?.query_map([t], |r| r.get(0))?.collect::<R<_>>()?;
        return copy_ends(src, dst, &format!("\"{t}\""), n, [&format!("SELECT * FROM \"{t}\" ORDER BY {}", key.join(",")), &format!("SELECT * FROM \"{t}\" ORDER BY {} DESC", key.join(" DESC,"))]);
    };
    let mut ins = dst.prepare(&format!("INSERT OR IGNORE INTO \"{t}\" VALUES({})", vec!["?"; n].join(",")))?;
    // 读到坏处就把编号加一再试, 直到越过坏掉的那几页。编号不复用, 但不会特别稀疏
    let (mut last, mut misses) = (0i64, 0);
    while misses < 200_000 {
        let r = (|| -> R<()> {
            let mut rows = q.query([last])?;
            while let Some(r) = rows.next()? {
                let id: i64 = r.get(0)?;
                if id <= last {
                    return Err(rusqlite::Error::InvalidQuery); // 坏掉的页会让顺序错乱
                }
                let v = (1..=n).map(|i| value(r, i)).collect::<R<Vec<_>>>()?;
                ins.execute(params_from_iter(v))?;
                (last, misses) = (id, 0);
            }
            Ok(())
        })();
        let Err(e) = r else { return Ok(()) };
        skippable(e)?;
        (last, misses) = (last + 1, misses + 1);
    }
    Ok(())
}

/// 正序读到坏处为止, 再倒序读到坏处为止
fn ends(src: &Connection, queries: [&str; 2], mut f: impl FnMut(&rusqlite::Row) -> R<()>) -> R<()> {
    for q in queries {
        let r = src.prepare(q).and_then(|mut s| {
            let mut rows = s.query([])?;
            while let Some(r) = rows.next()? { f(r)? }
            Ok(())
        });
        match r {
            Ok(()) => return Ok(()),
            Err(e) => skippable(e)?,
        }
    }
    Ok(())
}
fn copy_ends(src: &Connection, dst: &Connection, into: &str, n: usize, queries: [&str; 2]) -> R<()> {
    let mut ins = dst.prepare(&format!("INSERT OR IGNORE INTO {into} VALUES({})", vec!["?"; n].join(",")))?;
    ends(src, queries, |r| ins.execute(params_from_iter((0..n).map(|i| value(r, i)).collect::<R<Vec<_>>>()?)).map(|_| ()))
}

/// 给已打开的图库再开一条连接。文件不见了 (被移走、删除) 时必须报错:
/// 默认会在原处新建一个空图库, 备份随之变成空的, 下次打开也看不出图库丢了
fn reconnect(path: &Path) -> R<Connection> {
    if !path.exists() {
        return Err(refuse("找不到图库数据库文件, 它可能被移动或删除了"));
    }
    setup(Connection::open_with_flags(path, rusqlite::OpenFlags::default() - rusqlite::OpenFlags::SQLITE_OPEN_CREATE)?)
}
fn connect(path: &Path) -> R<Connection> {
    setup(Connection::open(path)?)
}
fn setup(c: Connection) -> R<Connection> {
    c.busy_timeout(std::time::Duration::from_secs(10))?;
    c.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA mmap_size=1073741824; PRAGMA cache_size=-32768;")?;
    c.set_prepared_statement_cache_capacity(64);
    Ok(c)
}

impl Catalog {
    pub fn open(path: &Path) -> R<Catalog> {
        let mut w = connect(path)?;
        w.execute_batch(SCHEMA)?;
        migrate(&mut w)?;
        people_columns(&w)?;
        recheck_eyes(&w)?;
        let reader = || -> R<_> {
            let r = connect(path)?;
            r.execute_batch("PRAGMA query_only=ON;")?;
            Ok(Mutex::new(r))
        };
        Ok(Catalog { read: reader()?, side: reader()?, write: Mutex::new(w), path: path.into() })
    }

    pub fn query(&self, f: &Filter) -> R<Vec<Cell>> {
        let mut q = String::from("SELECT a.id,a.taken,a.grp,a.width,a.height,a.issues,a.score,a.rating,a.flag,a.suggestion,a.raw,a.edit IS NOT NULL,a.favorite,a.analyzed=1,a.version,(a.raw=1 AND EXISTS(SELECT 1 FROM assets t WHERE t.stem=a.stem AND t.raw=0 AND t.trashed=a.trashed)) FROM assets a WHERE ");
        let mut args: Vec<Sql> = vec![];
        q += if f.scope == "trash" { "a.trashed=1" } else { "a.trashed=0" };
        match f.scope.as_str() {
            "favorites" => q += " AND a.favorite=1",
            "picks" => q += " AND a.flag=1",
            "rejects" => q += " AND a.flag=-1",
            "unreviewed" => q += " AND a.flag=0",
            "edited" => q += " AND a.edit IS NOT NULL",
            "album" | "person" | "batch" | "group" => {
                q += match f.scope.as_str() {
                    "album" => " AND a.id IN (SELECT asset FROM album_assets WHERE album=?)",
                    "person" => " AND a.id IN (SELECT asset FROM faces WHERE person=?)",
                    "batch" => " AND a.batch=?",
                    _ => " AND a.grp=?",
                };
                args.push(f.id.into());
            }
            _ => {}
        }
        if f.pairs {
            q += " AND NOT ";
            if let Some(h) = hidden_twin_in(&f.scope) {
                q += &h;
                args.push(f.id.into());
            } else {
                q += HIDDEN_TWIN;
            }
        }
        if f.min_rating > 0 {
            q += " AND a.rating>=?";
            args.push((f.min_rating as i64).into());
        }
        match f.kind.as_str() {
            "raw" => q += " AND a.raw=1",
            "other" => q += " AND a.raw=0",
            _ => {}
        }
        if f.issues != 0 {
            q += " AND (a.issues & ?)<>0";
            args.push((f.issues as i64).into());
        }
        if f.suggestion != 0 {
            q += " AND a.flag=0 AND a.suggestion=?";
            args.push((f.suggestion.signum() as i64).into());
        }
        if !f.tag.is_empty() {
            q += " AND a.id IN (SELECT asset FROM tags WHERE tag=?)";
            args.push(f.tag.clone().into());
        }
        for w in f.text.split_whitespace() {
            q += &format!(" AND (a.name LIKE ? ESCAPE '\\' OR a.camera LIKE ? ESCAPE '\\' OR a.lens LIKE ? ESCAPE '\\' OR a.id IN (SELECT asset FROM tags WHERE tag IN ({MATCHING_TAGS})) OR a.id IN (SELECT f.asset FROM faces f JOIN people p ON p.id=f.person WHERE p.name LIKE ? ESCAPE '\\'))");
            let p = format!("%{}%", w.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
            let tags = serde_json::to_string(f.tag_words.get(w).map_or(&[][..], |t| t)).unwrap();
            args.extend([p.clone(), p.clone(), p.clone(), p.clone(), tags, p].map(Sql::from));
        }
        let dir = if f.ascending { "ASC" } else { "DESC" };
        let key = match f.sort.as_str() {
            "score" => "a.score",
            "name" => "a.name COLLATE NOCASE",
            "added" => "a.id",
            _ => "a.taken",
        };
        q += &format!(" ORDER BY {key} {dir}, a.id {dir}");
        let c = self.read.lock().unwrap();
        let mut st = c.prepare_cached(&q)?;
        let rows = st.query_map(params_from_iter(args), |r| {
            let b = |i, v| -> R<u8> { Ok(if r.get::<_, bool>(i)? { v } else { 0 }) };
            Ok(Cell {
                id: r.get(0)?, taken: r.get(1)?, group: r.get(2)?, width: r.get::<_, Option<u32>>(3)?.unwrap_or(0), height: r.get::<_, Option<u32>>(4)?.unwrap_or(0),
                issues: r.get(5)?, score: r.get(6)?, rating: r.get(7)?, flag: r.get(8)?, suggestion: r.get(9)?,
                bits: b(10, 1)? | b(11, 2)? | b(12, 4)? | b(13, 8)? | b(15, 16)?, version: r.get(14)?,
            })
        })?;
        let mut cells: Vec<Cell> = rows.collect::<R<_>>()?;
        if f.best {
            // 在当前结果里比较: 用户选中的优先, 其次评分。最好的那张不在范围内时, 整组也不会消失
            let mut top: std::collections::HashMap<i64, Cell> = Default::default();
            for c in cells.iter().filter(|c| c.group != 0) {
                let t = top.entry(c.group).or_insert(*c);
                if c.flag.cmp(&t.flag).then(c.score.total_cmp(&t.score)).then(t.id.cmp(&c.id)).is_gt() {
                    *t = *c;
                }
            }
            cells.retain(|c| c.group == 0 || top[&c.group].id == c.id);
        }
        Ok(cells)
    }

    pub fn call(&self, request: &str) -> Result<Value, String> {
        let op: Op = serde_json::from_str(request).map_err(|e| format!("请求格式错误: {e}"))?;
        self.run(op).map_err(|e| explain(&e))
    }

    fn run(&self, op: Op) -> R<Value> {
        let read_only = matches!(op, Op::Detail { .. } | Op::Edit { .. } | Op::Pending { .. } | Op::People { .. } | Op::Albums { .. } | Op::Check | Op::Unreachable | Op::Tags { .. } | Op::Paths | Op::StaleFaces { .. } | Op::Twins { .. } | Op::Counts { .. });
        if read_only {
            let side = matches!(op, Op::People { .. } | Op::Albums { .. } | Op::Tags { .. } | Op::Counts { .. } | Op::StaleFaces { .. });
            return read(&if side { &self.side } else { &self.read }.lock().unwrap(), op);
        }
        if let Op::Choose(r) = &op {
            return pick::preview(&self.path, r);
        }
        if let Op::Backup { to } = &op {
            backup(&self.path, to)?;
            return Ok(json!(null));
        }
        if let Op::Compact = op {
            self.write.lock().unwrap().execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM; PRAGMA optimize;")?;
            return Ok(json!(null));
        }
        let grouped = if let Op::Cluster { threshold, model } = op { Some((group(&self.read, threshold, model)?, threshold)) } else { None };
        let mut c = self.write.lock().unwrap();
        let tx = c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let v = if let Some((faces, threshold)) = grouped { regroup(&tx, faces, threshold)? } else { write(&tx, op)? };
        tx.commit()?;
        Ok(v)
    }
}

fn read(c: &Connection, op: Op) -> R<Value> {
    let list = |q: &str, p: &[&dyn rusqlite::ToSql], f: &dyn Fn(&rusqlite::Row) -> R<Value>| -> R<Value> { Ok(Value::Array(c.prepare_cached(q)?.query_map(p, f)?.collect::<R<_>>()?)) };
    Ok(match op {
        Op::Detail { id } => {
            let faces = list("SELECT f.x,f.y,f.w,f.h,f.quality,f.eyes,f.gaze,f.sharp,f.person,p.name,f.id FROM faces f LEFT JOIN people p ON p.id=f.person WHERE f.asset=? ORDER BY f.w*f.h DESC", &[&id], &|r| {
                Ok(json!({"id":r.get::<_,i64>(10)?,"rect":[r.get::<_,f64>(0)?,r.get::<_,f64>(1)?,r.get::<_,f64>(2)?,r.get::<_,f64>(3)?],"quality":r.get::<_,f64>(4)?,"eyes":r.get::<_,f64>(5)?,"gaze":r.get::<_,f64>(6)?,"sharp":r.get::<_,f64>(7)?,"person":r.get::<_,Option<i64>>(8)?,"name":r.get::<_,Option<String>>(9)?}))
            })?;
            let tags = list("SELECT tag FROM tags WHERE asset=? ORDER BY conf DESC", &[&id], &|r| Ok(json!(r.get::<_, String>(0)?)))?;
            c.prepare_cached("SELECT id,path,name,size,taken,width,height,camera,lens,iso,aperture,shutter,focal,raw,rating,flag,favorite,score,issues,suggestion,version,grp,trashed FROM assets WHERE id=?")?
                .query_row([id], |r| {
                    Ok(json!({"id":r.get::<_,i64>(0)?,"path":r.get::<_,String>(1)?,"name":r.get::<_,String>(2)?,"size":r.get::<_,i64>(3)?,"taken":r.get::<_,f64>(4)?,
                        "width":r.get::<_,i64>(5)?,"height":r.get::<_,i64>(6)?,"camera":r.get::<_,Option<String>>(7)?,"lens":r.get::<_,Option<String>>(8)?,"iso":r.get::<_,Option<f64>>(9)?,
                        "aperture":r.get::<_,Option<f64>>(10)?,"shutter":r.get::<_,Option<f64>>(11)?,"focal":r.get::<_,Option<f64>>(12)?,"raw":r.get::<_,bool>(13)?,"rating":r.get::<_,i64>(14)?,
                        "flag":r.get::<_,i64>(15)?,"favorite":r.get::<_,bool>(16)?,"score":r.get::<_,f64>(17)?,"issues":r.get::<_,i64>(18)?,"suggestion":r.get::<_,i64>(19)?,"version":r.get::<_,i64>(20)?,
                        "group":r.get::<_,i64>(21)?,"trashed":r.get::<_,bool>(22)?,"faces":faces,"tags":tags}))
                })
                .optional()?
                .unwrap_or(Value::Null)
        }
        Op::Edit { id } => json!(c.prepare_cached("SELECT edit FROM assets WHERE id=?")?.query_row([id], |r| r.get::<_, Option<String>>(0)).optional()?.flatten()),
        Op::Pending { limit } => list(&format!("SELECT id,path,raw FROM assets a WHERE analyzed=0 AND trashed=0 AND NOT {HIDDEN_TWIN} ORDER BY id LIMIT ?"), &[&limit], &|r| Ok(json!({"id":r.get::<_,i64>(0)?,"path":r.get::<_,String>(1)?,"raw":r.get::<_,bool>(2)?})))?,
        // 成对的 RAW 与 JPEG 在合并显示时只算一张, 与点进去看到的张数一致
        Op::People { pairs } => list(
            // CROSS JOIN 固定先后: 从每个人的脸找照片。MATERIALIZED: 张数只算一遍, 不在筛选与排序时重算
            &format!("WITH q AS MATERIALIZED (SELECT p.id,p.name,p.pinned,count(DISTINCT {}) n,(SELECT g.id FROM faces g CROSS JOIN assets a ON a.id=g.asset WHERE g.person=p.id AND a.trashed=0 ORDER BY g.quality DESC LIMIT 1) cover \
             FROM people p CROSS JOIN faces f ON f.person=p.id CROSS JOIN assets b ON b.id=f.asset AND b.trashed=0 GROUP BY p.id) \
             SELECT q.id,q.name,q.n,c.asset||'|'||c.x||'|'||c.y||'|'||c.w||'|'||c.h FROM q LEFT JOIN faces c ON c.id=q.cover WHERE q.n>1 OR q.name IS NOT NULL OR q.pinned=1 ORDER BY q.name IS NULL, q.n DESC",
                if pairs { "CASE WHEN b.raw=0 THEN coalesce((SELECT min(r.id) FROM assets r CROSS JOIN faces h ON h.asset=r.id AND h.person=p.id WHERE r.stem=b.stem AND r.raw=1 AND r.trashed=0),b.id) ELSE b.id END" } else { "b.id" }), &[], &|r| {
                let cover: Vec<f64> = r.get::<_, Option<String>>(3)?.unwrap_or_default().split('|').filter_map(|s| s.parse().ok()).collect();
                Ok(json!({"id":r.get::<_,i64>(0)?,"name":r.get::<_,Option<String>>(1)?,"count":r.get::<_,i64>(2)?,"asset":cover.first().map(|v|*v as i64).unwrap_or(0),"rect":cover.get(1..).unwrap_or(&[])}))
            })?,
        Op::Albums { pairs } => list(
            // CROSS JOIN: 从相簿成员出发, 否则 SQLite 可能对每个相簿都扫一遍全部照片
            &format!("SELECT id,name,(SELECT count(*) FROM album_assets x CROSS JOIN assets a ON a.id=x.asset WHERE x.album=albums.id AND a.trashed=0{}) FROM albums ORDER BY name COLLATE NOCASE",
                if pairs { " AND NOT (a.raw=0 AND EXISTS(SELECT 1 FROM assets r CROSS JOIN album_assets y ON y.asset=r.id AND y.album=x.album WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=0))" } else { "" }), &[], &|r| Ok(json!({"id":r.get::<_,i64>(0)?,"name":r.get::<_,String>(1)?,"count":r.get::<_,i64>(2)?})))?,
        Op::Unreachable => list("SELECT id,path,raw FROM assets WHERE analyzed=? AND trashed=0", &[&UNREACHABLE], &|r| Ok(json!({"id":r.get::<_,i64>(0)?,"path":r.get::<_,String>(1)?,"raw":r.get::<_,bool>(2)?})))?,
        Op::Check => {
            let m: String = c.query_row("PRAGMA quick_check(1)", [], |r| r.get(0))?;
            if m == "ok" { Value::Null } else { json!(m) }
        }
        // 先数全部, 再减去废纸篓里的: 不必为每个标签去查它的照片
        Op::Tags { limit } => list("SELECT tag,sum(k) n FROM (SELECT tag,count(*) k FROM tags GROUP BY tag UNION ALL SELECT tag,-count(*) FROM tags WHERE asset IN (SELECT id FROM assets WHERE trashed=1) GROUP BY tag) \
             GROUP BY tag HAVING n>0 ORDER BY n DESC,tag LIMIT ?", &[&limit], &|r| Ok(json!({"tag":r.get::<_,String>(0)?,"count":r.get::<_,i64>(1)?})))?,
        Op::Paths => {
            let mut q = c.prepare_cached("SELECT id,path,name,size,mtime,taken FROM assets")?;
            let v = q.query_map([], |r| Ok(json!({"id": r.get::<_, i64>(0)?, "path": r.get::<_, String>(1)?, "name": r.get::<_, String>(2)?, "size": r.get::<_, i64>(3)?, "mtime": r.get::<_, f64>(4)?, "taken": r.get::<_, f64>(5)?})))?;
            json!(v.collect::<R<Vec<_>>>()?)
        }
        Op::StaleFaces { model } => json!(c.prepare_cached("SELECT count(DISTINCT f.asset) FROM faces f JOIN assets a ON a.id=f.asset WHERE f.model<>? AND a.trashed=0")?.query_row([model], |r| r.get::<_, i64>(0))?),
        Op::Twins { ids } => json!(with_twins(c, ids, true)?),
        Op::Counts { pairs } => c
            .prepare_cached(&format!("SELECT total(trashed=0),total(trashed=0 AND favorite),total(trashed=0 AND flag=1),total(trashed=0 AND flag=-1),total(trashed=0 AND flag=0),total(trashed=0 AND edit IS NOT NULL),total(trashed),total(trashed=0 AND analyzed=0 AND NOT {HIDDEN_TWIN}),max(batch),total(trashed=0 AND analyzed={UNREACHABLE} AND NOT {HIDDEN_TWIN}),total(trashed=0 AND analyzed={SKIPPED} AND NOT {HIDDEN_TWIN}) FROM assets a{}", if pairs { format!(" WHERE NOT {HIDDEN_TWIN}") } else { String::new() }))?
            .query_row([], |r| {
                let g = |i| -> R<i64> { Ok(r.get::<_, f64>(i)? as i64) };
                Ok(json!({"all":g(0)?,"favorites":g(1)?,"picks":g(2)?,"rejects":g(3)?,"unreviewed":g(4)?,"edited":g(5)?,"trash":g(6)?,"pending":g(7)?,"last_batch":r.get::<_,Option<i64>>(8)?.unwrap_or(0),"unreachable":g(9)?,"damaged":g(10)?}))
            })?,
        _ => unreachable!("写操作不走读连接"),
    })
}

fn write(c: &Connection, op: Op) -> R<Value> {
    let exec = |q: &str, p: &[&dyn rusqlite::ToSql]| -> R<usize> { c.prepare_cached(q)?.execute(p) };
    Ok(match op {
        Op::Import { items } => {
            let batch: i64 = c.query_row("SELECT coalesce(max(batch),0)+1 FROM assets", [], |r| r.get(0))?;
            let mut ins = c.prepare_cached("INSERT INTO assets(path,name,size,mtime,taken,width,height,camera,lens,iso,aperture,shutter,focal,raw,batch,stem,id) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(path) DO NOTHING")?;
            // 编号永不复用: 缩略图缓存以编号命名, 复用会让新照片显示旧照片的图
            let mut id: i64 = c.query_row("SELECT max(coalesce((SELECT max(id) FROM assets),0),(SELECT v FROM meta WHERE k='last_id'))", [], |r| r.get(0))?;
            let mut known = c.prepare_cached("SELECT id FROM assets WHERE path=?")?;
            let mut n = 0;
            let mut skipped = vec![];
            for i in &items {
                if let Some(old) = known_by_other_case(c, &i.path)? {
                    skipped.push(old);
                    continue;
                }
                let k = ins.execute(params![i.path, i.name, i.size, i.mtime, i.taken, i.width, i.height, i.camera, i.lens, i.iso, i.aperture, i.shutter, i.focal, i.raw, batch, stem(&i.path), id + 1])?;
                id += k as i64;
                n += k;
                if k == 0 {
                    skipped.push(known.query_row([&i.path], |r| r.get(0))?);
                }
            }
            split_strangers(c)?;
            // 跳过的照片里仍在废纸篓的: 图库里看不到它们, 要让用户知道
            let trashed: Vec<i64> = c.prepare_cached(&format!("SELECT id FROM assets WHERE trashed=1 AND id {IN_IDS} ORDER BY id"))?.query_map([ids_json(&skipped)], |r| r.get(0))?.collect::<R<_>>()?;
            json!({"added": n, "skipped": items.len() - n, "batch": batch, "trashed": trashed})
        }
        Op::Mark { ids, rating, flag, favorite, trashed, pairs } => {
            let ids = with_twins(c, ids, pairs)?;
            let n = exec(
                &format!("UPDATE assets SET rating=coalesce(?2,rating),flag=coalesce(?3,flag),favorite=coalesce(?4,favorite),trashed=coalesce(?5,trashed) WHERE id {IN_IDS}"),
                &[&ids_json(&ids), &rating.map(|r| r.min(5)), &flag.map(|f| f.signum()), &favorite, &trashed],
            )?;
            json!(n)
        }
        Op::SaveEdit { ids, edit } => json!(exec(&format!("UPDATE assets SET edit=?2,version=version+1 WHERE id {IN_IDS}"), &[&ids_json(&ids), &edit])?),
        // 损坏的 JSON 会让 json_extract 报错并中断整条语句, 先判断
        Op::LutReplaced { name } => json!(exec("UPDATE assets SET version=version+1 WHERE CASE WHEN json_valid(edit) THEN json_extract(edit,'$.lut.name') END=?1", &[&name])?),
        Op::SaveAnalysis { id, metrics, faces, tags, print, model } => {
            let (score, issues) = cull::evaluate(&metrics, &faces);
            let n = exec("UPDATE assets SET analyzed=1,score=?2,issues=?3,metrics=?4 WHERE id=?1", &[&id, &score, &issues, &serde_json::to_string(&metrics).unwrap()])?;
            if n == 0 {
                return Ok(Value::Null); // 分析期间照片被移除
            }
            // 重新分析会换掉所有脸; 位置重合的脸沿用用户给出的归属, 姓名才不会丢
            let mut known: Vec<([f32; 4], Option<i64>, bool)> = c
                .prepare_cached("SELECT f.x,f.y,f.w,f.h,f.person,f.fixed FROM faces f LEFT JOIN people p ON p.id=f.person WHERE f.asset=? AND (f.fixed=1 OR p.name IS NOT NULL OR p.pinned=1)")?
                .query_map([id], |r| Ok(([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?], r.get(4)?, r.get(5)?)))?
                .collect::<R<_>>()?;
            exec("DELETE FROM faces WHERE asset=?", &[&id])?;
            exec("DELETE FROM tags WHERE asset=?", &[&id])?;
            let mut added: Vec<(i64, [f32; 4])> = vec![];
            for f in &faces {
                let mut e = floats(&f.embedding);
                cull::normalize(&mut e);
                exec("INSERT INTO faces(model,asset,x,y,w,h,quality,eyes,gaze,sharp,v,id) VALUES(?,?,?,?,?,?,?,?,?,?,?,1+max(coalesce((SELECT max(id) FROM faces),0),(SELECT v FROM meta WHERE k='last_face')))", &[&model, &id, &f.rect[0], &f.rect[1], &f.rect[2], &f.rect[3], &f.quality, &f.eyes_open, &f.gaze, &f.sharp, &(!e.is_empty()).then(|| blob(&e))])?;
                added.push((c.last_insert_rowid(), f.rect));
            }
            // 先配重合最多的一对, 挨得近的两张脸不会互换姓名
            while let Some((o, k, n)) = known.iter().enumerate().flat_map(|(k, a)| added.iter().enumerate().map(move |(n, b)| (cull::overlap(&a.0, &b.1), k, n))).max_by(|a, b| a.0.total_cmp(&b.0)) {
                if o < 0.3 {
                    break;
                }
                let ((_, person, fixed), (face, _)) = (known.swap_remove(k), added.swap_remove(n));
                exec("UPDATE faces SET person=?2,fixed=?3 WHERE id=?1", &[&face, &person, &fixed])?;
            }
            for (t, conf) in &tags {
                exec("INSERT OR REPLACE INTO tags VALUES(?,?,?)", &[&id, t, conf])?;
            }
            let mut p = floats(&print);
            if !p.is_empty() {
                cull::normalize(&mut p);
                exec("INSERT OR REPLACE INTO prints VALUES(?,?)", &[&id, &blob(&p)])?;
            }
            json!({"score": score, "issues": issues})
        }
        // 没看过内容就不能给建议: 清掉旧建议, 也不参与评判
        Op::SkipAnalysis { id, missing } => json!(exec("UPDATE assets SET analyzed=?2,suggestion=0,grp=0,issues=issues&~128 WHERE id=?1", &[&id, &if missing { UNREACHABLE } else { SKIPPED }])?),
        Op::Requeue { ids } => json!(exec(&format!("UPDATE assets SET analyzed=0 WHERE analyzed=?2 AND id {IN_IDS}"), &[&ids_json(&ids), &UNREACHABLE])?),
        Op::ResetAnalysis => json!(exec("UPDATE assets SET analyzed=0", &[])?),
        Op::Judge { strictness } => {
            // 有同名 RAW 的 JPEG 不参与: 否则两者会被当成连拍, 其中一张被建议淘汰
            exec(&format!("UPDATE assets AS a SET grp=0,suggestion=0,issues=issues&~128 WHERE {HIDDEN_TWIN} AND (grp<>0 OR suggestion<>0)"), &[])?;
            let shots: Vec<Shot> = c
                .prepare_cached(&format!("SELECT a.id,a.taken,a.score,a.issues,coalesce(a.camera,''),p.v FROM assets a LEFT JOIN prints p ON p.asset=a.id WHERE a.analyzed=1 AND a.trashed=0 AND NOT {HIDDEN_TWIN} ORDER BY 5,a.taken,a.id"))?
                .query_map([], |r| Ok(Shot { id: r.get(0)?, taken: r.get(1)?, score: r.get(2)?, issues: r.get(3)?, camera: r.get(4)?, print: r.get::<_, Option<Vec<u8>>>(5)?.map(|b| unblob(&b)).unwrap_or_default() }))?
                .collect::<R<_>>()?;
            // 只写有变化的行, 重复评判几乎零写入
            let mut up = c.prepare_cached("UPDATE assets SET grp=?2,suggestion=?3,issues=?4 WHERE id=?1 AND (grp<>?2 OR suggestion<>?3 OR issues<>?4)")?;
            let mut n = 0;
            for v in cull::judge(&shots, strictness.clamp(0.0, 1.0)) {
                n += up.execute(params![v.id, v.group, v.suggestion, v.issues])?;
            }
            json!(n)
        }
        // 人工标记优先, AI 建议不覆盖
        Op::AcceptSuggestions { ids } => {
            let n = exec(&format!("UPDATE assets SET flag=suggestion WHERE flag=0 AND suggestion<>0 AND id {IN_IDS}"), &[&ids_json(&ids)])?;
            exec(&format!("UPDATE assets AS a SET flag=(SELECT r.flag FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=a.trashed) WHERE a.flag=0 AND {HIDDEN_TWIN} AND a.stem IN (SELECT stem FROM assets WHERE id {IN_IDS})"), &[&ids_json(&ids)])?;
            json!(n)
        }
        Op::ApplyPicks(a) => json!(pick::apply(c, a)?),
        Op::UndoPicks(a) => { pick::undo(c, a)?; json!(null) }
        Op::RenamePerson { id, name } => {
            need_person(c, id)?;
            let name = name.trim();
            // 在库里查同名, 不靠界面: 照片都在废纸篓的人物不会显示, 否则会出现两个同名的人
            if let Some(same) = named(c, name, Some(id))? {
                return merge(c, id, same);
            }
            let back = before(c, &[id], &[], None)?;
            exec("UPDATE people SET name=nullif(?2,'') WHERE id=?1", &[&id, &name])?;
            back
        }
        Op::MergePeople { from, into } => merge(c, from, into)?,
        Op::AssignFaces { faces, person, name } => {
            let name = name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty());
            let (person, new) = match (person, name) {
                (Some(p), _) => {
                    need_person(c, p)?;
                    (Some(p), None)
                }
                // 已有同名人物就归给他, 不另建一个
                (None, Some(n)) => match named(c, &n, None)? {
                    Some(p) => (Some(p), None),
                    None => {
                        exec(NEW_PERSON, &[&n])?;
                        (Some(c.last_insert_rowid()), Some(c.last_insert_rowid()))
                    }
                },
                (None, None) => (None, None),
            };
            let back = before(c, person.as_slice(), &faces, new)?;
            if exec(&format!("UPDATE faces SET person=?2,fixed=1 WHERE id {IN_IDS}"), &[&ids_json(&faces), &person])? == 0 {
                return Err(fail("照片刚重新分析过, 请再选一次"));
            }
            exec("UPDATE people SET pinned=1 WHERE id=?", &[&person])?;
            json!({"person": person, "before": back})
        }
        Op::RemoveFromPerson { id, ids, pairs } => {
            // 被隐藏的同名 JPEG 也要移出, 否则 RAW 一走它就冒出来
            let j = ids_json(&with_twins(c, ids, pairs)?);
            let faces: Vec<i64> = c.prepare_cached(&format!("SELECT id FROM faces WHERE person=?2 AND asset {IN_IDS}"))?.query_map(params![j, id], |r| r.get(0))?.collect::<R<_>>()?;
            let back = before(c, &[id], &faces, None)?;
            exec(&format!("UPDATE faces SET person=NULL,fixed=1 WHERE id {IN_IDS}"), &[&ids_json(&faces)])?;
            back
        }
        Op::RestorePeople { state } => restore(c, &serde_json::from_str(&state).map_err(|e| fail(&e.to_string()))?)?,
        Op::CreateAlbum { name } => {
            exec("INSERT INTO albums(name) VALUES(?)", &[&name])?;
            json!(c.last_insert_rowid())
        }
        Op::RenameAlbum { id, name } => json!(exec("UPDATE albums SET name=?2 WHERE id=?1", &[&id, &name])?),
        Op::DeleteAlbum { id } => json!(exec("DELETE FROM albums WHERE id=?", &[&id])?),
        Op::AddToAlbum { id, ids } => json!(exec("INSERT OR IGNORE INTO album_assets SELECT ?2,value FROM json_each(?1)", &[&ids_json(&ids), &id])?),
        Op::RemoveFromAlbum { id, ids, pairs } => json!(exec(&format!("DELETE FROM album_assets WHERE album=?2 AND asset {IN_IDS}"), &[&ids_json(&with_twins(c, ids, pairs)?), &id])?),
        Op::Relocate { items } => {
            // 新位置若已作为另一张照片导入过, 保持原样, 不合并
            let mut up = c.prepare_cached("UPDATE OR IGNORE assets SET path=?,name=?,stem=?,analyzed=CASE analyzed WHEN 3 THEN 0 ELSE analyzed END WHERE id=?")?;
            let mut n = 0;
            for i in &items {
                // 那个文件已是图库里的另一张, 只是大小写不同: 两条记录指向同一个文件的话, 删一张会带走另一张
                if known_by_other_case(c, &i.path)?.is_some() {
                    continue;
                }
                n += up.execute(params![i.path, i.name, stem(&i.path), i.id])?;
            }
            split_strangers(c)?;
            json!(n)
        }
        Op::Remove { ids } => {
            let j = ids_json(&ids);
            let paths: Vec<String> = c.prepare_cached(&format!("SELECT path FROM assets WHERE id {IN_IDS}"))?.query_map([&j], |r| r.get(0))?.collect::<R<_>>()?;
            exec(&format!("DELETE FROM assets WHERE id {IN_IDS}"), &[&j])?;
            json!(paths)
        }
        _ => unreachable!("读操作不走写连接"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    pub(super) struct Tmp(pub(super) Catalog, std::path::PathBuf);
    impl Drop for Tmp { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.1); } }
    pub(super) fn open(tag: &str) -> Tmp {
        // cargo test 默认并行; 目录必须每次调用都唯一, 否则 Drop 会删掉另一个测试正在用的库
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let d = std::env::temp_dir().join(format!("dfcat-{tag}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        Tmp(Catalog::open(&d.join("c.db")).unwrap(), d)
    }
    fn fill(c: &Catalog, n: usize) {
        let items: Vec<_> = (0..n).map(|i| json!({"path":format!("/p/{i}.ARW"),"name":format!("IMG_{i}.ARW"),"taken":i as f64,"raw":i%2==0,"camera":"ILCE-7M4"})).collect();
        c.call(&json!({"op":"import","items":items}).to_string()).unwrap();
    }
    pub(super) fn ids(c: &Catalog, f: Filter) -> Vec<i64> { c.query(&f).unwrap().iter().map(|c| c.id).collect() }
    pub(super) fn f(scope: &str) -> Filter { Filter { scope: scope.into(), ..Default::default() } }

    #[test]
    fn import_mark_query() {
        let t = open("a"); let c = &t.0;
        fill(c, 10);
        assert_eq!(c.call(r#"{"op":"import","items":[{"path":"/p/1.ARW","name":"x"}]}"#).unwrap()["skipped"], 1);
        c.call(r#"{"op":"mark","ids":[1,2,3],"flag":1,"rating":9}"#).unwrap();
        c.call(r#"{"op":"mark","ids":[3],"trashed":true}"#).unwrap();
        assert_eq!(ids(c, f("picks")), [2, 1]);
        assert_eq!(ids(c, f("trash")), [3]);
        assert_eq!(ids(c, Filter { min_rating: 5, ..f("all") }), [2, 1]);
        assert_eq!(ids(c, Filter { kind: "raw".into(), ascending: true, ..f("all") }), [1, 5, 7, 9]);
        // LIKE 通配符必须按字面处理
        assert_eq!(ids(c, Filter { text: "%".into(), ..f("all") }).len(), 0);
        assert_eq!(ids(c, Filter { text: "img_4 ilce".into(), ..f("all") }), [5]);
        assert_eq!(c.call(r#"{"op":"counts"}"#).unwrap()["all"], 9);
        assert!(c.call("{}").is_err());
    }
    #[test]
    fn search_by_translated_tag() {
        let t = open("w"); let c = &t.0;
        fill(c, 3);
        for (id, tags) in [(1, json!([["blue_sky", 0.9], ["mountain", 0.8]])), (2, json!([["ocean", 0.9]]))] {
            c.call(&json!({"op":"save_analysis","id":id,"metrics":{},"faces":[],"tags":tags,"print":""}).to_string()).unwrap();
        }
        let find = |text: &str, words: Value| ids(c, serde_json::from_value(json!({"scope":"all","text":text,"tag_words":words})).unwrap());
        assert_eq!(find("蓝天", json!({"蓝天":["blue_sky"]})), [1]);
        assert_eq!(find("蓝天 山", json!({"蓝天":["blue_sky"],"山":["mountain","hill"]})), [1]);
        // 每个词都要符合, 可以分别落在主题与文件名上
        assert!(find("蓝天 海", json!({"蓝天":["blue_sky"],"海":["ocean"]})).is_empty());
        assert_eq!(find("海 img_1", json!({"海":["ocean"]})), [2]);
        // 标识符按整词相等比较, 通配符不起作用
        assert!(find("水", json!({"水":["%","ocea_"]})).is_empty());
        assert_eq!(find("sky", json!({})), [1]);
    }
    #[test]
    fn raw_jpeg_pairs() {
        let t = open("p"); let c = &t.0;
        c.call(r#"{"op":"import","items":[{"path":"/a/X.CR3","name":"X.CR3","raw":true},{"path":"/a/x.JPG","name":"x.JPG"},{"path":"/b/X.jpg","name":"X.jpg"},{"path":"/a/Y.jpg","name":"Y.jpg"}]}"#).unwrap();
        let on = |s: &str| Filter { pairs: true, ascending: true, ..f(s) };
        assert_eq!(ids(c, on("all")), [1, 3, 4]);
        assert_eq!(c.query(&on("all")).unwrap()[0].bits & 16, 16);
        assert_eq!(ids(c, f("all")).len(), 4);
        assert_eq!(c.call(r#"{"op":"counts","pairs":true}"#).unwrap()["all"], 3);
        // 删掉 RAW 时同名 JPEG 一起走, 不会突然冒出来
        c.call(r#"{"op":"mark","ids":[1],"trashed":true,"pairs":true}"#).unwrap();
        assert_eq!(ids(c, on("all")), [3, 4]);
        assert_eq!(c.call(r#"{"op":"twins","ids":[1]}"#).unwrap(), json!([1, 2]));
    }
    #[test]
    fn twins_are_not_a_burst() {
        let t = open("tw"); let c = &t.0;
        c.call(r#"{"op":"import","items":[{"path":"/a/X.CR3","name":"X","raw":true,"taken":5},{"path":"/a/X.JPG","name":"X","taken":5}]}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"pending","limit":9}"#).unwrap().as_array().unwrap().len(), 1);
        assert_eq!(c.call(r#"{"op":"counts"}"#).unwrap()["pending"], 1);
        for id in [1, 2] {
            c.call(&json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.9,"aesthetic":0.6},"faces":[],"tags":[],"print":"AACAPwAAAAA="}).to_string()).unwrap();
        }
        c.call(r#"{"op":"judge","strictness":0.5}"#).unwrap();
        let v = c.query(&f("all")).unwrap();
        assert!(v.iter().all(|c| c.group == 0 && c.suggestion >= 0 && c.issues == 0));
        c.call(r#"{"op":"accept_suggestions","ids":[1]}"#).unwrap();
        assert_eq!(ids(c, f("picks")).len(), 2);
    }
    #[test]
    fn backup_and_relocate() {
        let t = open("b"); let c = &t.0;
        c.call(r#"{"op":"import","items":[{"path":"/a/X.CR3","name":"X.CR3","raw":true},{"path":"/b/X.JPG","name":"X.JPG"}]}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"relocate","items":[{"id":2,"path":"/a/X.JPG","name":"X.JPG"},{"id":1,"path":"/a/X.JPG","name":"X.JPG"}]}"#).unwrap(), 1);
        assert_eq!(ids(c, Filter { pairs: true, ..f("all") }), [1]);
        let to = t.1.join("copy.db");
        c.call(&json!({"op":"backup","to":to}).to_string()).unwrap();
        let b = Catalog::open(&to).unwrap();
        assert_eq!(b.call(r#"{"op":"paths"}"#).unwrap(), c.call(r#"{"op":"paths"}"#).unwrap());
    }
    #[test]
    fn ids_are_never_reused() {
        let t = open("r"); let c = &t.0;
        fill(c, 3);
        c.call(r#"{"op":"remove","ids":[2,3]}"#).unwrap();
        c.call(r#"{"op":"import","items":[{"path":"/n","name":"n"}]}"#).unwrap();
        assert_eq!(ids(c, f("all")).iter().max(), Some(&4));
    }
    #[test]
    fn migrates_old_library() {
        let t = open("m");
        let p = t.1.join("old.db");
        let o = Connection::open(&p).unwrap();
        o.execute_batch(SCHEMA).unwrap();
        o.execute_batch("INSERT INTO assets(path,name,taken,batch,raw) VALUES('/a/Z.NEF','Z.NEF',0,1,1),('/a/Z.jpg','Z.jpg',0,1,0); PRAGMA user_version=1;").unwrap();
        drop(o);
        let c = Catalog::open(&p).unwrap();
        assert_eq!(ids(&c, Filter { pairs: true, ..f("all") }), [1]);
        assert_eq!(ids(&Catalog::open(&p).unwrap(), f("all")).len(), 2);
    }
    #[test]
    fn edits_bump_version() {
        let t = open("e"); let c = &t.0;
        fill(c, 2);
        c.call(r#"{"op":"save_edit","ids":[1],"edit":"{\"exposure\":1}"}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"edit","id":1}"#).unwrap(), json!("{\"exposure\":1}"));
        let cell = c.query(&f("edited")).unwrap()[0];
        assert!(cell.version == 1 && cell.bits & 2 != 0);
        c.call(r#"{"op":"save_edit","ids":[1],"edit":null}"#).unwrap();
        assert!(ids(c, f("edited")).is_empty());
    }
    #[test]
    fn replaced_lut_bumps_only_its_photos() {
        let t = open("lut"); let c = &t.0;
        fill(c, 4);
        for (id, edit) in [(1, r#"{"lut":{"name":"夜 '景","amount":50}}"#), (2, r#"{"lut":{"name":"别的"}}"#), (3, "坏的 {")] {
            c.call(&json!({"op":"save_edit","ids":[id],"edit":edit}).to_string()).unwrap();
        }
        assert_eq!(c.call(&json!({"op":"lut_replaced","name":"夜 '景"}).to_string()).unwrap(), json!(1));
        let mut v: Vec<_> = c.query(&f("all")).unwrap().iter().map(|x| (x.id, x.version)).collect();
        v.sort();
        assert_eq!(v, [(1, 2), (2, 1), (3, 1), (4, 0)]);
        assert_eq!(c.call(r#"{"op":"edit","id":1}"#).unwrap(), json!(r#"{"lut":{"name":"夜 '景","amount":50}}"#));
    }
    #[test]
    fn analysis_people_and_names_survive_recluster() {
        let t = open("c"); let c = &t.0;
        fill(c, 4);
        // f32 [1,0] 与 [0,1] 的 base64
        let (a, b) = ("AACAPwAAAAA=", "AAAAAAAAgD8=");
        assert_eq!(floats(a), [1.0, 0.0]);
        for (id, e) in [(1, a), (2, a), (3, b), (4, b)] {
            c.call(&json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.8,"aesthetic":0.5},"faces":[{"rect":[0.1,0.1,0.3,0.3],"quality":0.9,"eyes_open":1,"gaze":1,"sharp":0.9,"embedding":e}],"tags":[["portrait",0.9]],"print":a}).to_string()).unwrap();
        }
        assert_eq!(c.call(r#"{"op":"cluster","threshold":0.8}"#).unwrap(), 2);
        let p = c.call(r#"{"op":"people"}"#).unwrap();
        assert_eq!((p.as_array().unwrap().len(), &p[0]["count"], p[0]["rect"].as_array().unwrap().len()), (2, &json!(2), 4));
        let pid = p[0]["id"].as_i64().unwrap();
        c.call(&json!({"op":"rename_person","id":pid,"name":"小林"}).to_string()).unwrap();
        c.call(r#"{"op":"cluster","threshold":0.8}"#).unwrap();
        let p = c.call(r#"{"op":"people"}"#).unwrap();
        assert!(p.as_array().unwrap().len() == 2 && p[0]["name"] == "小林" && p[0]["id"] == pid);
        assert_eq!(ids(c, Filter { text: "小林".into(), ..f("all") }).len(), 2);
        c.call(&json!({"op":"merge_people","from":p[1]["id"],"into":pid}).to_string()).unwrap();
        assert_eq!(ids(c, Filter { id: pid, ..f("person") }).len(), 4);
        c.call(r#"{"op":"judge","strictness":0.5}"#).unwrap();
        c.call(r#"{"op":"mark","ids":[4],"flag":-1}"#).unwrap();
        c.call(r#"{"op":"accept_suggestions","ids":[1,2,3,4]}"#).unwrap();
        assert!(ids(c, f("rejects")).contains(&4));
        // 级联删除, 且返回原文件路径
        assert_eq!(c.call(r#"{"op":"remove","ids":[1]}"#).unwrap(), json!(["/p/0.ARW"]));
        assert_eq!(ids(c, Filter { id: pid, ..f("person") }).len(), 3);
        assert_eq!(c.call(r#"{"op":"tags","limit":5}"#).unwrap()[0]["count"], 3);
        assert_eq!(c.call(r#"{"op":"detail","id":2}"#).unwrap()["faces"][0]["name"], "小林");
    }
    #[test]
    fn albums() {
        let t = open("d"); let c = &t.0;
        fill(c, 3);
        let a = c.call(r#"{"op":"create_album","name":"婚礼"}"#).unwrap().as_i64().unwrap();
        c.call(&json!({"op":"add_to_album","id":a,"ids":[1,2,2]}).to_string()).unwrap();
        assert_eq!(ids(c, Filter { id: a, ..f("album") }).len(), 2);
        c.call(&json!({"op":"remove_from_album","id":a,"ids":[1]}).to_string()).unwrap();
        assert_eq!(c.call(r#"{"op":"albums"}"#).unwrap()[0]["count"], 1);
        c.call(r#"{"op":"compact"}"#).unwrap();
    }

    /// 统计与搜索改写过查询方式, 结果必须与直白的写法逐项相同
    #[test]
    fn fast_queries_match_plain_ones() {
        let t = open("eq"); let c = &t.0;
        let mut seed = 7u64;
        let mut r = |k: u64| { seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); (seed >> 33) % k };
        let items: Vec<_> = (0..400).map(|i| json!({"path":format!("/p/{}.{}", i / 2 + i % 2 * (i / 2 % 3 / 2) * 1000, if i % 2 == 0 { "ARW" } else { "JPG" }),"name":format!("I{i}"),"taken":i as f64,"raw":i%2==0})).collect();
        c.call(&json!({"op":"import","items":items}).to_string()).unwrap();
        {
            let w = c.write.lock().unwrap();
            w.execute_batch("INSERT INTO people(name,pinned) VALUES('甲',0),(NULL,0),('乙_x',0),(NULL,1),(NULL,0),('没有照片',0); INSERT INTO albums(name) VALUES('b'),('A'),('空');").unwrap();
            for id in 1..=400i64 {
                for _ in 0..r(3) { w.execute("INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,person) VALUES(?,?,0.1,0.2,0.3,?,1,1,1,?)", params![id, r(9) as f64 / 10.0, r(4) as f64 / 4.0, 1 + r(5) as i64]).unwrap(); }
                for _ in 0..r(4) { w.execute("INSERT OR IGNORE INTO tags VALUES(?,?,0.5)", params![id, ["sky", "blue_sky", "blueXsky", "ocean", "%", "Sky"][r(6) as usize]]).unwrap(); }
                for a in 1..=2 { if r(3) == 0 { w.execute("INSERT INTO album_assets VALUES(?,?)", [a, id]).unwrap(); } }
            }
            w.execute("INSERT INTO tags VALUES(400,'只在废纸篓',1)", []).unwrap();
            w.execute("UPDATE assets SET trashed=1 WHERE id%7=0 OR id=400", []).unwrap();
        }
        let plain = |q: &str| -> Vec<Vec<Sql>> {
            let w = c.write.lock().unwrap();
            let mut s = w.prepare(q).unwrap();
            let n = s.column_count();
            s.query_map([], |r| (0..n).map(|i| r.get(i)).collect()).unwrap().collect::<R<_>>().unwrap()
        };
        let int = |v: &Value| Sql::Integer(v.as_i64().unwrap());
        for pairs in [false, true] {
            let twin = |j: &str| format!("SELECT min(r.id) FROM assets r JOIN {j} WHERE r.stem=b.stem AND r.raw=1 AND r.trashed=0");
            let one = if pairs { format!("CASE WHEN b.raw=0 THEN coalesce(({}),b.id) ELSE b.id END", twin("faces h ON h.asset=r.id AND h.person=p.id")) } else { "b.id".into() };
            let want = plain(&format!("SELECT p.id,count(DISTINCT {one}) n,(SELECT g.asset FROM faces g JOIN assets a ON a.id=g.asset WHERE g.person=p.id AND a.trashed=0 ORDER BY g.quality DESC,g.asset,g.id LIMIT 1),(SELECT g.x FROM faces g JOIN assets a ON a.id=g.asset WHERE g.person=p.id AND a.trashed=0 ORDER BY g.quality DESC,g.asset,g.id LIMIT 1)
                FROM people p JOIN faces f ON f.person=p.id JOIN assets b ON b.id=f.asset AND b.trashed=0 GROUP BY p.id HAVING n>1 OR p.name IS NOT NULL OR p.pinned=1 ORDER BY p.name IS NULL,n DESC"));
            let got = c.call(&json!({"op":"people","pairs":pairs}).to_string()).unwrap();
            let got: Vec<_> = got.as_array().unwrap().iter().map(|p| vec![int(&p["id"]), int(&p["count"]), int(&p["asset"]), Sql::Real(p["rect"][0].as_f64().unwrap())]).collect();
            assert!(got.len() >= 4);
            assert_eq!(got, want);

            let hide = if pairs { format!(" AND NOT (b.raw=0 AND ({}) IS NOT NULL)", twin("album_assets y ON y.asset=r.id AND y.album=x.album")) } else { String::new() };
            let want = plain(&format!("SELECT id,(SELECT count(*) FROM album_assets x JOIN assets b ON b.id=x.asset WHERE x.album=albums.id AND b.trashed=0{hide}) FROM albums ORDER BY name COLLATE NOCASE"));
            let got = c.call(&json!({"op":"albums","pairs":pairs}).to_string()).unwrap();
            assert_eq!(got.as_array().unwrap().iter().map(|a| vec![int(&a["id"]), int(&a["count"])]).collect::<Vec<_>>(), want);
            for a in &want {
                let (Sql::Integer(id), Sql::Integer(n)) = (&a[0], &a[1]) else { panic!() };
                assert_eq!(ids(c, Filter { id: *id, pairs, ..f("album") }).len() as i64, *n, "侧栏张数与打开后一致");
            }
        }
        let want = plain("SELECT tag,count(*) n FROM tags t JOIN assets a ON a.id=t.asset WHERE a.trashed=0 GROUP BY tag ORDER BY n DESC,tag");
        for limit in [3, 100] {
            let got = c.call(&json!({"op":"tags","limit":limit}).to_string()).unwrap();
            assert_eq!(got.as_array().unwrap().iter().map(|t| vec![Sql::Text(t["tag"].as_str().unwrap().into()), int(&t["count"])]).collect::<Vec<_>>(), want[..want.len().min(limit)]);
        }
        for (word, tags) in [("sky", vec![]), ("SKY", vec![]), ("e_s", vec![]), ("%", vec![]), ("海", vec!["ocean", "没有这个", "%"]), ("乙", vec![]), ("无", vec![])] {
            let like = format!("'%{}%' ESCAPE '\\'", word.replace('%', "\\%").replace('_', "\\_"));
            let list = tags.iter().map(|t| format!("'{t}'")).collect::<Vec<_>>().join(",");
            let want = plain(&format!("SELECT id FROM assets a WHERE trashed=0 AND (name LIKE {like} OR id IN (SELECT asset FROM tags WHERE tag LIKE {like} OR tag IN ({list})) OR id IN (SELECT asset FROM faces f JOIN people p ON p.id=f.person WHERE p.name LIKE {like})) ORDER BY taken DESC,id DESC"));
            let got = ids(c, serde_json::from_value(json!({"scope":"all","text":word,"tag_words":{word:tags}})).unwrap());
            assert_eq!(got.into_iter().map(|i| vec![Sql::Integer(i)]).collect::<Vec<_>>(), want, "{word}");
        }
    }
    /// 侧栏统计正在算时, 网格与单张照片照样能查
    #[test]
    fn sidebar_does_not_block_photos() {
        let t = open("side"); let c = &t.0;
        fill(c, 3);
        let busy = c.side.lock().unwrap();
        assert_eq!(ids(c, f("all")).len(), 3);
        assert_eq!(c.call(r#"{"op":"detail","id":2}"#).unwrap()["id"], 2);
        drop(busy);
        // 写入后两个连接都立即看到新数据
        c.call(r#"{"op":"mark","ids":[1],"trashed":true}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"counts"}"#).unwrap()["all"], 2);
    }

    // ---- 以下对应 2026-12-29 审查中复现的问题 ----
    const PAIR: &str = r#"{"op":"import","items":[{"path":"/a/X.CR3","name":"X.CR3","raw":true},{"path":"/a/X.JPG","name":"X.JPG"}]}"#;
    /// f32 [1,0]、[0,1]、[0.8,0.6]
    const E1: &str = "AACAPwAAAAA=";
    const E2: &str = "AAAAAAAAgD8=";
    fn analyze(c: &Catalog, id: i64, faces: &[(f32, &str)]) {
        let faces: Vec<_> = faces.iter().map(|(x, e)| json!({"rect":[x,0.1,0.2,0.3],"quality":0.9,"eyes_open":1,"gaze":1,"sharp":0.9,"embedding":e})).collect();
        c.call(&json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.8,"aesthetic":0.5},"faces":faces,"tags":[],"print":""}).to_string()).unwrap();
    }
    fn cluster(c: &Catalog) { c.call(r#"{"op":"cluster","threshold":0.8}"#).unwrap(); }
    fn people(c: &Catalog) -> Vec<(Option<String>, i64)> {
        c.call(r#"{"op":"people","pairs":true}"#).unwrap().as_array().unwrap().iter().map(|p| (p["name"].as_str().map(Into::into), p["count"].as_i64().unwrap())).collect()
    }
    fn pid(c: &Catalog, i: usize) -> i64 { c.call(r#"{"op":"people"}"#).unwrap()[i]["id"].as_i64().unwrap() }
    fn face(c: &Catalog, asset: i64, i: usize) -> Value { c.call(&json!({"op":"detail","id":asset}).to_string()).unwrap()["faces"][i].clone() }

    #[test]
    fn deleting_trashed_raw_keeps_live_jpeg() {
        let t = open("k"); let c = &t.0;
        c.call(PAIR).unwrap();
        c.call(r#"{"op":"mark","ids":[1],"trashed":true}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"twins","ids":[1]}"#).unwrap(), json!([1]));
        c.call(r#"{"op":"mark","ids":[1],"rating":5,"pairs":true}"#).unwrap();
        assert_eq!(c.query(&f("all")).unwrap()[0].rating, 0);
        // 两张都在废纸篓时仍一起删除
        c.call(r#"{"op":"mark","ids":[2],"trashed":true}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"twins","ids":[1]}"#).unwrap(), json!([1, 2]));
    }
    #[test]
    fn unreadable_photo_is_never_suggested_for_rejection() {
        let t = open("u"); let c = &t.0;
        fill(c, 3);
        analyze(c, 1, &[]);
        c.call(r#"{"op":"skip_analysis","id":2,"missing":true}"#).unwrap();
        c.call(r#"{"op":"skip_analysis","id":3}"#).unwrap();
        c.call(r#"{"op":"judge","strictness":1.0}"#).unwrap();
        for v in c.query(&f("all")).unwrap() { assert!(v.id == 1 || (v.suggestion == 0 && v.bits & 8 == 0)); }
        c.call(r#"{"op":"accept_suggestions","ids":[1,2,3]}"#).unwrap();
        assert!(!ids(c, f("rejects")).iter().any(|i| *i > 1));
        let pending = || c.call(r#"{"op":"pending","limit":9}"#).unwrap().as_array().unwrap().iter().map(|v| v["id"].as_i64().unwrap()).collect::<Vec<_>>();
        assert!(pending().is_empty());
        // 硬盘接回来后重试读不到的, 不重试损坏的
        assert_eq!(c.call(r#"{"op":"unreachable"}"#).unwrap()[0]["id"], 2);
        c.call(r#"{"op":"requeue","ids":[1,2,3]}"#).unwrap();
        assert_eq!(pending(), [2]);
        c.call(r#"{"op":"skip_analysis","id":2,"missing":true}"#).unwrap();
        c.call(r#"{"op":"relocate","items":[{"id":2,"path":"/new/1.ARW","name":"1.ARW"}]}"#).unwrap();
        assert_eq!(pending(), [2]);
    }
    #[test]
    fn names_survive_reanalysis() {
        let t = open("n"); let c = &t.0;
        fill(c, 4);
        let all = |dx: f32| { analyze(c, 1, &[(0.1 + dx, E1), (0.35 + dx, E2)]); analyze(c, 2, &[(0.1 + dx, E1)]); analyze(c, 3, &[(0.1 + dx, E2)]); analyze(c, 4, &[(0.5 + dx, E2)]); };
        all(0.0);
        cluster(c);
        let who = |a| face(c, a, 0)["person"].as_i64().unwrap();
        c.call(&json!({"op":"rename_person","id":who(2),"name":"小林"}).to_string()).unwrap();
        c.call(&json!({"op":"rename_person","id":who(3),"name":"小王"}).to_string()).unwrap();
        c.call(r#"{"op":"reset_analysis"}"#).unwrap();
        // 重新检测时位置略有出入, 相邻两张脸也不能互换
        all(0.03);
        cluster(c);
        let mut p = people(c);
        p.sort();
        assert_eq!(p, [(Some("小林".into()), 2), (Some("小王".into()), 3)]);
        let one: Vec<_> = (0..2).map(|i| face(c, 1, i)).collect();
        for v in one { assert_eq!(v["name"], if v["rect"][0].as_f64().unwrap() < 0.3 { "小林" } else { "小王" }); }
    }
    #[test]
    fn merging_unnamed_people_survives_recluster() {
        let t = open("g"); let c = &t.0;
        fill(c, 5);
        for (i, e) in [(1, E1), (2, E1), (3, E2), (4, E2)] { analyze(c, i, &[(0.1, e)]); }
        cluster(c);
        let kept = pid(c, 0);
        cluster(c);
        assert_eq!(pid(c, 0), kept, "重新分组后未命名人物的编号应不变");
        c.call(&json!({"op":"merge_people","from":pid(c, 1),"into":kept}).to_string()).unwrap();
        cluster(c);
        assert_eq!((people(c), pid(c, 0)), (vec![(None, 4)], kept));
        // 之后新增的照片也归到合并后的人物
        analyze(c, 5, &[(0.1, E2)]);
        cluster(c);
        assert_eq!(people(c), [(None, 5)]);
    }
    #[test]
    fn corrected_faces_stay_corrected() {
        let t = open("f"); let c = &t.0;
        fill(c, 5);
        for i in 1..=5 { analyze(c, i, &[(0.1, E1)]); }
        cluster(c);
        let p = pid(c, 0);
        // 移出: 不会被下次分组收回去, 重新分析后仍有效
        c.call(&json!({"op":"remove_from_person","id":p,"ids":[5]}).to_string()).unwrap();
        cluster(c);
        analyze(c, 5, &[(0.11, E1)]);
        cluster(c);
        assert_eq!((people(c), face(c, 5, 0)["person"].clone()), (vec![(None, 4)], Value::Null));
        // 改成新人物: 只动这一张, 不把同组其他照片带走
        let q = c.call(&json!({"op":"assign_faces","faces":[face(c, 4, 0)["id"]],"name":" 小王 "}).to_string()).unwrap()["person"].clone();
        cluster(c);
        assert_eq!(people(c), [(Some("小王".into()), 1), (None, 3)]);
        // 同名归到同一人; 撤销移出
        assert_eq!(c.call(&json!({"op":"assign_faces","faces":[face(c, 5, 0)["id"]],"name":"小王"}).to_string()).unwrap()["person"], q);
        c.call(&json!({"op":"assign_faces","faces":[face(c, 5, 0)["id"]],"person":p}).to_string()).unwrap();
        cluster(c);
        assert_eq!(people(c), [(Some("小王".into()), 1), (None, 4)]);
    }
    #[test]
    fn scope_shows_jpeg_when_raw_is_elsewhere() {
        let t = open("s"); let c = &t.0;
        c.call(PAIR).unwrap();
        let a = c.call(r#"{"op":"create_album","name":"x"}"#).unwrap().as_i64().unwrap();
        let shown = || (ids(c, Filter { id: a, pairs: true, ..f("album") }), c.call(r#"{"op":"albums","pairs":true}"#).unwrap()[0]["count"].as_i64().unwrap());
        c.call(&json!({"op":"add_to_album","id":a,"ids":[2]}).to_string()).unwrap();
        assert_eq!(shown(), (vec![2], 1));
        c.call(&json!({"op":"add_to_album","id":a,"ids":[1]}).to_string()).unwrap();
        assert_eq!(shown(), (vec![1], 1));
        // 人物同理
        analyze(c, 2, &[(0.1, E1)]);
        let q = c.call(&json!({"op":"assign_faces","faces":[face(c, 2, 0)["id"]],"name":"小林"}).to_string()).unwrap()["person"].as_i64().unwrap();
        let shown = || (ids(c, Filter { id: q, pairs: true, ..f("person") }), people(c)[0].1);
        assert_eq!(shown(), (vec![2], 1));
        analyze(c, 1, &[(0.1, E1)]);
        cluster(c);
        assert_eq!(people(c).len(), 1);
        c.call(&json!({"op":"assign_faces","faces":[face(c, 1, 0)["id"]],"person":q}).to_string()).unwrap();
        assert_eq!(shown(), (vec![1], 1));
    }
    #[test]
    fn check_finds_damage_anywhere() {
        let t = open("z"); let c = &t.0;
        fill(c, 3000);
        c.call(r#"{"op":"compact"}"#).unwrap();
        assert_eq!(c.call(r#"{"op":"check"}"#).unwrap(), Value::Null);
        let copy = t.1.join("copy.db");
        c.call(&json!({"op":"backup","to":copy}).to_string()).unwrap();
        let good = std::fs::read(&copy).unwrap();
        let pages = good.len() / 4096;
        for k in 0..40 {
            let p = 1 + k * (pages - 1) / 40;
            let mut bad = good.clone();
            bad[p * 4096..(p + 1) * 4096].fill(0x5a);
            let q = t.1.join(format!("bad{k}.db"));
            std::fs::write(&q, bad).unwrap();
            let found = Catalog::open(&q).map(|b| b.call(r#"{"op":"check"}"#).map_or(true, |v| !v.is_null())).unwrap_or(true);
            assert!(found, "第 {p} 页损坏没有发现");
        }
    }
    /// 写坏符合条件的页, 返回页数
    fn spoil(p: &Path, hit: impl Fn(usize, &[u8]) -> bool) -> usize {
        let mut d = std::fs::read(p).unwrap();
        let mut n = 0;
        for (i, page) in d.chunks_mut(4096).enumerate().skip(1) {
            if hit(i, page) { page.fill(0x5a); n += 1; }
        }
        std::fs::write(p, d).unwrap();
        n
    }
    fn has(page: &[u8], s: &str) -> bool { page.windows(s.len()).any(|w| w == s.as_bytes()) }
    /// 照片表里含编辑内容的叶子页, 每 5 页坏一页
    fn spoil_edits(p: &Path) -> usize { spoil(p, |i, b| b[0] == 0x0d && i % 5 == 0 && has(b, "exposure")) }

    /// 有编辑、评分、人物、相簿的图库, 存成一个没有日志的文件
    fn rich(t: &Tmp, n: usize) -> std::path::PathBuf {
        let c = &t.0;
        fill(c, n);
        let all: Vec<i64> = (1..=n as i64).collect();
        c.call(&json!({"op":"mark","ids":all,"rating":4}).to_string()).unwrap();
        c.call(&json!({"op":"save_edit","ids":all,"edit":json!({"exposure":1,"pad":"x".repeat(200)}).to_string()}).to_string()).unwrap();
        c.call(r#"{"op":"create_album","name":"旅行相簿"}"#).unwrap();
        c.call(&json!({"op":"add_to_album","id":1,"ids":all}).to_string()).unwrap();
        analyze(c, 1, &[(0.1, E1)]);
        analyze(c, 2, &[(0.1, E1)]);
        cluster(c);
        c.call(&json!({"op":"rename_person","id":pid(c, 0),"name":"小林"}).to_string()).unwrap();
        let p = t.1.join("damaged.db");
        c.call(&json!({"op":"backup","to":p}).to_string()).unwrap();
        p
    }
    fn rescued(t: &Tmp, from: &Path) -> (Value, Catalog) {
        let to = t.1.join("rescued.db");
        let before = std::fs::read(from).unwrap();
        let v = salvage(from, &to).unwrap();
        assert!(before == std::fs::read(from).unwrap(), "抢救不能改动原文件");
        let c = Catalog::open(&to).unwrap();
        assert_eq!(c.call(r#"{"op":"check"}"#).unwrap(), Value::Null);
        let orphans: i64 = c.write.lock().unwrap().query_row("SELECT count(*) FROM pragma_foreign_key_check", [], |r| r.get(0)).unwrap();
        assert_eq!(orphans, 0);
        (v, c)
    }

    #[test]
    fn salvage_keeps_everything_when_only_an_index_is_bad() {
        let t = open("s1");
        let p = rich(&t, 2000);
        let root: usize = Connection::open(&p).unwrap().query_row("SELECT rootpage FROM sqlite_master WHERE name='i_taken'", [], |r| r.get(0)).unwrap();
        assert_eq!(spoil(&p, |i, _| i + 1 == root), 1);
        let (v, c) = rescued(&t, &p);
        assert_eq!(v, json!({"assets":2000,"bare":0,"edits":0,"people":0,"albums":0}));
        assert_eq!(ids(&c, Filter { min_rating: 4, ..f("edited") }).len(), 2000);
        assert_eq!(people(&c), [(Some("小林".into()), 2)]);
        assert_eq!(c.call(r#"{"op":"albums"}"#).unwrap()[0]["count"], 2000);
    }
    #[test]
    fn salvage_skips_bad_rows_and_keeps_the_photos() {
        let t = open("s2");
        let p = rich(&t, 2000);
        assert!(spoil_edits(&p) > 5);
        let (v, c) = rescued(&t, &p);
        let (whole, bare) = (v["assets"].as_u64().unwrap() as usize, v["bare"].as_u64().unwrap() as usize);
        assert!(bare > 0 && whole > 1000, "{v}");
        assert_eq!(whole + bare, 2000, "每张照片都还在图库里");
        let edited = ids(&c, f("edited"));
        assert_eq!(edited.len(), whole);
        assert_eq!(c.call(r#"{"op":"albums"}"#).unwrap()[0]["count"], 2000);
        // 补回的照片能正常显示、打开、重新编辑
        let lost = ids(&c, f("all")).into_iter().find(|i| !edited.contains(i)).unwrap();
        let d = c.call(&json!({"op":"detail","id":lost}).to_string()).unwrap();
        assert_eq!((d["path"].as_str().unwrap(), d["taken"].as_f64().unwrap()), (format!("/p/{}.ARW", lost - 1).as_str(), (lost - 1) as f64));
        assert_eq!(d["raw"], (lost - 1) % 2 == 0);
        c.call(&json!({"op":"save_edit","ids":[lost],"edit":"{}"}).to_string()).unwrap();
        fill(&c, 2001);
        assert_eq!(ids(&c, f("all")).len(), 2001);
    }
    /// 各种坏法: 整页清零、内容错乱、换成别的页、文件变短。抢救不能崩溃, 得到的图库必须完好可用
    #[test]
    fn salvage_survives_any_damage() {
        let t = open("s5");
        let p = rich(&t, 600);
        let good = std::fs::read(&p).unwrap();
        let pages = good.len() / 4096;
        let mut seed = 7u64;
        let mut next = |n: usize| { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; seed as usize % n };
        let mut whole = 0;
        for k in 0..60 {
            let mut bad = good.clone();
            for _ in 0..1 + next(4) {
                let (a, b) = (1 + next(pages - 1), 1 + next(pages - 1));
                match k % 4 {
                    0 => bad[a * 4096..(a + 1) * 4096].fill(0),
                    1 => for _ in 0..40 { bad[a * 4096 + next(4096)] = next(256) as u8 },
                    2 => bad.copy_within(b * 4096..(b + 1) * 4096, a * 4096),
                    _ => bad.truncate((bad.len() / 4096 - 1 - next(5)) * 4096 + 100),
                }
            }
            std::fs::write(&p, bad).unwrap();
            let to = t.1.join(format!("r{k}.db"));
            let v = salvage(&p, &to).unwrap_or_else(|e| panic!("第 {k} 次: {e}"));
            let c = Catalog::open(&to).unwrap();
            assert_eq!(c.call(r#"{"op":"check"}"#).unwrap(), Value::Null, "第 {k} 次");
            for op in [r#"{"op":"people"}"#, r#"{"op":"albums"}"#, r#"{"op":"counts"}"#, r#"{"op":"paths"}"#, r#"{"op":"tags","limit":9}"#, r#"{"op":"cluster","threshold":0.8}"#, r#"{"op":"judge","strictness":0.5}"#] {
                c.call(op).unwrap_or_else(|e| panic!("第 {k} 次 {op}: {e}"));
            }
            for id in ids(&c, f("all")).into_iter().step_by(20).chain([1, 2]) {
                c.call(&json!({"op":"detail","id":id}).to_string()).unwrap_or_else(|e| panic!("第 {k} 次 {id}: {e}"));
            }
            whole += v["assets"].as_u64().unwrap();
        }
        assert!(whole > 60 * 600 * 8 / 10, "大部分照片应完整读出, 实际 {whole}");
    }
    #[test]
    fn salvage_keeps_groups_when_names_are_lost() {
        let t = open("s3");
        let p = rich(&t, 50);
        assert!(spoil(&p, |_, b| has(b, "小林") || has(b, "旅行相簿")) >= 2);
        let (v, c) = rescued(&t, &p);
        assert_eq!((&v["people"], &v["albums"], &v["assets"]), (&json!(1), &json!(1), &json!(50)));
        assert_eq!(c.call(r#"{"op":"albums"}"#).unwrap()[0]["count"], 50);
        assert_eq!(people(&c), [(None, 2)]);
    }
    /// 照片都删掉的人物仍留着名字: 再用同一个名字时不能出现两个同名的人
    #[test]
    fn reusing_name_of_vanished_person() {
        for legacy in [false, true] {
            let t = open(if legacy { "p20" } else { "p21" }); let c = &t.0;
            fill(c, 5);
            for (id, e) in [(1, E1), (2, E1), (3, E2), (4, E2)] { analyze(c, id, &[(0.1, e)]); }
            cluster(c);
            let who = |id| face(c, id, 0)["person"].as_i64().unwrap();
            let (a, b) = (who(1), who(3));
            assert!(a < b);
            rename(c, a, "小林").unwrap();
            c.call(r#"{"op":"remove","ids":[1,2]}"#).unwrap();
            if legacy {
                // 旧版本留下的图库里已经有两个同名的
                c.write.lock().unwrap().execute("UPDATE people SET name='小林',pinned=1 WHERE id=?", [b]).unwrap();
            } else {
                rename(c, b, "小林").unwrap();
            }
            analyze(c, 5, &[(0.1, E1)]);
            c.call(&json!({"op":"assign_faces","faces":[face(c, 5, 0)["id"]],"name":"小林"}).to_string()).unwrap();
            assert_eq!(people(c), [(Some("小林".into()), 3)], "旧图库: {legacy}");
        }
    }
    /// 旧版误判成闭眼的照片升级后重新分析一次, 只做一次; 手动标记与人物不受影响
    #[test]
    fn wrongly_closed_eyes_are_reanalyzed_once() {
        let t = open("e1");
        fill(&t.0, 3);
        let p = t.1.join("eyes.db");
        let c = Catalog::open(&p).unwrap();
        c.call(&json!({"op":"import","items":(1..=3).map(|i| json!({"path":format!("/e/{i}.jpg"),"name":"x"})).collect::<Vec<_>>()}).to_string()).unwrap();
        let shut = |c: &Catalog, id: i64, eyes: f32| { c.call(&json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.9},"faces":[{"rect":[0.1,0.1,0.2,0.3],"quality":0.9,"eyes_open":eyes,"gaze":1,"sharp":0.9,"embedding":E1}],"tags":[],"print":""}).to_string()).unwrap(); };
        for (id, eyes) in [(1, 0.0), (2, 0.9), (3, 0.0)] { shut(&c, id, eyes); }
        c.call(&json!({"op":"assign_faces","faces":[face(&c, 1, 0)["id"]],"name":"小林"}).to_string()).unwrap();
        c.call(r#"{"op":"mark","ids":[3],"flag":1}"#).unwrap();
        c.write.lock().unwrap().execute_batch("UPDATE assets SET suggestion=-1 WHERE id=1; DELETE FROM meta WHERE k='landmarks';").unwrap();
        drop(c);
        let c = Catalog::open(&p).unwrap();
        let state = |c: &Catalog| -> Vec<(i64, i64, i64)> {
            c.write.lock().unwrap().prepare("SELECT analyzed,suggestion,flag FROM assets ORDER BY id").unwrap().query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap().collect::<R<_>>().unwrap()
        };
        assert_eq!(state(&c), [(0, 0, 0), (1, 0, 0), (0, 0, 1)]);
        assert_eq!(face(&c, 1, 0)["name"], "小林");
        shut(&c, 1, 0.0);
        drop(c);
        assert_eq!(state(&Catalog::open(&p).unwrap())[0].0, 1, "真的闭眼不会每次打开都重来");
    }
    /// 抢救后仍要认得哪些脸出自哪个模型, 否则不同模型的特征又会混在一起分组
    #[test]
    fn salvage_keeps_face_models_and_people() {
        let t = open("s5");
        fill(&t.0, 3);
        for (id, model) in [(1, 0), (2, 77), (3, 77)] { analyze_with(&t.0, id, model, &[1.0, 0.0]); }
        cluster_with(&t.0, 77, 0.45);
        let p = t.1.join("damaged.db");
        t.0.call(&json!({"op":"backup","to":p}).to_string()).unwrap();
        let (_, c) = rescued(&t, &p);
        assert_eq!(c.call(r#"{"op":"stale_faces","model":77}"#).unwrap(), 1);
        assert_eq!(face(&c, 2, 0)["person"], face(&c, 3, 0)["person"]);
        assert!(face(&c, 1, 0)["person"].is_null());
        // 抢救后编号仍不复用
        let last = face(&c, 3, 0)["id"].as_i64().unwrap();
        analyze_with(&c, 3, 77, &[1.0, 0.0]);
        assert!(face(&c, 3, 0)["id"].as_i64().unwrap() > last);
    }
    #[test]
    fn salvage_upgrades_old_library() {
        let t = open("s4");
        let p = t.1.join("old.db");
        let o = Connection::open(&p).unwrap();
        o.execute_batch(SCHEMA).unwrap();
        o.execute_batch("INSERT INTO assets(path,name,taken,batch,raw,rating) VALUES('/a/Z.NEF','Z.NEF',0,1,1,5),('/a/Z.jpg','Z.jpg',0,1,0,0); PRAGMA user_version=1;").unwrap();
        drop(o);
        let (v, c) = rescued(&t, &p);
        assert_eq!(v["assets"], 2);
        assert_eq!(ids(&c, Filter { pairs: true, min_rating: 5, ..f("all") }), [1]);
    }
    #[test]
    fn closing_folds_the_log_into_the_file() {
        let t = open("cl");
        let p = t.1.join("one.db");
        let c = Catalog::open(&p).unwrap();
        fill(&c, 100);
        drop(c);
        // macOS 的 SQLite 关闭后保留日志文件, 但应已清空; 替换图库时只搬主文件, 依赖这一点
        assert_eq!(std::fs::metadata(t.1.join("one.db-wal")).map_or(0, |m| m.len()), 0);
    }
    #[test]
    fn failed_backup_leaves_nothing_behind() {
        let t = open("fb");
        let p = rich(&t, 2000);
        assert!(spoil_edits(&p) > 5);
        let to = t.1.join("new.db");
        let left = || std::fs::read_dir(&t.1).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).filter(|n| n.starts_with("new.db")).collect::<Vec<_>>();
        let e = Catalog::open(&p).unwrap().call(&json!({"op":"backup","to":to}).to_string()).unwrap_err();
        assert!(e.starts_with("图库数据库文件损坏"), "{e}");
        assert!(left().is_empty(), "{:?}", left());
        // 正常的备份是单个文件, 不带日志
        t.0.call(&json!({"op":"backup","to":to}).to_string()).unwrap();
        assert_eq!(left(), ["new.db"]);
    }
    #[test]
    fn only_real_damage_is_called_damage() {
        let e = |code| explain(&rusqlite::Error::SqliteFailure(rusqlite::ffi::Error::new(code), Some("malformed, not a database".into())));
        for code in [11, 26, 11 | 1 << 8, 11 | 3 << 8] { assert!(e(code).starts_with("图库数据库文件损坏"), "{code}"); }
        // 出错、无权限、占用、锁定、只读、读写失败、磁盘满、打不开
        for code in [1, 3, 5, 6, 8, 10, 10 | 33 << 8, 13, 14, 23] { assert!(!e(code).contains("损坏"), "{code}"); }
        let t = open("d");
        let q = t.0.write.lock().unwrap().query_row("SELECT value FROM json_each('{')", [], |r| r.get::<_, i64>(0)).unwrap_err();
        assert!(q.to_string().contains("malformed") && !explain(&q).contains("损坏"));
        std::fs::write(t.1.join("bad.db"), [0x5a; 8192]).unwrap();
        assert!(explain(&Catalog::open(&t.1.join("bad.db")).err().unwrap()).starts_with("图库数据库文件损坏"));
    }
    #[test]
    fn newer_library_is_refused_untouched() {
        let t = open("nv");
        let p = t.1.join("new.db");
        drop(Catalog::open(&p).unwrap());
        Connection::open(&p).unwrap().execute_batch("PRAGMA user_version=99;").unwrap();
        let e = explain(&Catalog::open(&p).err().unwrap());
        assert!(e.contains("请升级应用") && !e.contains("损坏"), "{e}");
        assert_eq!(Connection::open(&p).unwrap().query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 99);
    }
    /// 只用于测量: N=100000 cargo test --release big_library -- --ignored --nocapture
    #[test]
    #[ignore]
    fn big_library_timing() {
        let t = open("big");
        let n: usize = std::env::var("N").ok().and_then(|v| v.parse().ok()).unwrap_or(100_000);
        fill(&t.0, n);
        // 接近真实的体积: 每张一份特征、两张脸、两个标签, 三成有编辑
        t.0.write.lock().unwrap().execute_batch("BEGIN;
            WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM s WHERE i<50) INSERT INTO people(name) SELECT 'P'||i FROM s;
            INSERT INTO prints SELECT id,randomblob(3072) FROM assets;
            INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,person,v) SELECT id,0.1,0.1,0.2,0.2,0.5,0.5,0.5,0.5,1+id%50,randomblob(2048) FROM assets;
            INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,person,v) SELECT id,0.5,0.1,0.2,0.2,0.5,0.5,0.5,0.5,1+id%49,randomblob(2048) FROM assets;
            INSERT INTO tags SELECT id,'t'||(id%40),0.5 FROM assets; INSERT INTO tags SELECT id,'u'||(id%30),0.5 FROM assets;
            UPDATE assets SET analyzed=1,metrics='{\"sharp\":0.9,\"aesthetic\":0.6}'; UPDATE assets SET edit='{\"pad\":\"'||hex(randomblob(200))||'\"}' WHERE id%3=0; COMMIT;").unwrap();
        let p = t.1.join("lib.db");
        let time = |what: &str, f: &mut dyn FnMut()| { let s = std::time::Instant::now(); f(); println!("{what}: {:.0} ms", s.elapsed().as_secs_f64() * 1e3); };
        time("备份 (含检查与落盘)", &mut || { t.0.call(&json!({"op":"backup","to":p}).to_string()).unwrap(); });
        println!("{n} 张, {} MB", std::fs::metadata(&p).unwrap().len() >> 20);
        for _ in 0..3 {
            let mut c = None;
            time("打开", &mut || c = Some(Catalog::open(&p).unwrap()));
            time("quick_check", &mut || assert!(c.as_ref().unwrap().call(r#"{"op":"check"}"#).unwrap().is_null()));
        }
        spoil(&p, |i, b| b[0] == 0x0d && i % 50 == 0 && has(b, "ILCE"));
        time("抢救", &mut || println!("{}", salvage(&p, &t.1.join("r.db")).unwrap()));
    }
    #[test]
    fn strangers_with_same_name_are_not_twins() {
        let t = open("strangers"); let c = &t.0;
        let item = |n: &str, raw: bool, cam: &str, taken: f64| json!({"path":format!("/a/{n}"),"name":n,"raw":raw,"camera":cam,"taken":taken});
        let twins = |id: i64| c.call(&json!({"op":"twins","ids":[id]}).to_string()).unwrap();
        // 不同相机; 同机型但不是同一次; 正常的一对 (亚秒差); 缺机型仍按文件名
        c.call(&json!({"op":"import","items":[item("1.JPG", false, "A", 100.0), item("2.JPG", false, "B", 100.0), item("3.JPG", false, "B", 100.0), {"path":"/a/4.JPG","name":"4.JPG","taken":5.0}]}).to_string()).unwrap();
        c.call(&json!({"op":"import","items":[item("1.NEF", true, "B", 100.0), item("2.NEF", true, "B", 900.0), item("3.NEF", true, "B", 100.4), item("4.NEF", true, "B", 100.0)]}).to_string()).unwrap();
        assert_eq!((twins(5), twins(6), twins(7), twins(8)), (json!([5]), json!([6]), json!([3, 7]), json!([4, 8])));
        let mut shown = ids(c, serde_json::from_value(json!({"scope":"all","pairs":true})).unwrap());
        shown.sort();
        assert_eq!(shown, [1, 2, 5, 6, 7, 8]);
    }
    #[test]
    fn migrates_v2_library() {
        let t = open("v2");
        let p = t.1.join("old.db");
        let o = Connection::open(&p).unwrap();
        o.execute_batch(SCHEMA).unwrap();
        o.execute_batch("ALTER TABLE assets ADD COLUMN stem TEXT; CREATE INDEX i_stem ON assets(stem, raw, trashed); PRAGMA user_version=2;
            INSERT INTO assets(path,name,taken,batch,analyzed,score,suggestion,metrics,stem) VALUES('/a/1.jpg','1',0,1,1,0,-1,NULL,'/a/1'),('/a/2.jpg','2',0,1,1,0.7,1,'{}','/a/2');
            INSERT INTO people(name) VALUES('小林'); INSERT INTO faces(asset,x,y,w,h,person) VALUES(2,0.1,0.1,0.2,0.2,1);").unwrap();
        drop(o);
        let c = Catalog::open(&p).unwrap();
        let v = c.query(&Filter { ascending: true, sort: "added".into(), ..f("all") }).unwrap();
        assert_eq!((v[0].suggestion, v[1].suggestion), (0, 1));
        assert_eq!(c.call(r#"{"op":"requeue","ids":[1,2]}"#).unwrap(), 1);
        assert_eq!(people(&c), [(Some("小林".into()), 1)]);
    }

    // ---- 人物管理: 编号复用、撤销、同名、混用特征 ----
    fn b64(v: &[f32]) -> String {
        const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let bytes = blob(v);
        bytes.chunks(3).map(|c| { let n = c.iter().fold(0u32, |a, b| a << 8 | *b as u32) << (8 * (3 - c.len())); (0..=c.len()).map(|i| T[(n >> (18 - 6 * i) & 63) as usize] as char).collect::<String>() }).collect()
    }
    /// 平面上角度为 a 的单位向量
    fn dir(a: f32) -> String { b64(&[a.cos(), a.sin()]) }
    fn name(c: &Catalog, asset: i64, i: usize) -> Option<String> { face(c, asset, i)["name"].as_str().map(Into::into) }
    fn who(c: &Catalog, asset: i64) -> i64 { face(c, asset, 0)["person"].as_i64().unwrap() }
    fn rename(c: &Catalog, id: i64, n: &str) -> Result<Value, String> { c.call(&json!({"op":"rename_person","id":id,"name":n}).to_string()) }

    #[test]
    fn person_ids_are_never_reused() {
        let t = open("p1"); let c = &t.0;
        fill(c, 2);
        analyze(c, 1, &[(0.1, E1)]); analyze(c, 2, &[(0.1, E2)]);
        cluster(c);
        let gone = who(c, 1).max(who(c, 2));
        c.call(&json!({"op":"merge_people","from":gone,"into":who(c, 1).min(who(c, 2))}).to_string()).unwrap();
        c.call(&json!({"op":"assign_faces","faces":[face(c, 2, 0)["id"]],"name":"小王"}).to_string()).unwrap();
        assert_ne!(who(c, 2), gone, "被合并掉的编号给了另一个人");
    }
    #[test]
    fn face_ids_are_never_reused() {
        let t = open("p2"); let c = &t.0;
        fill(c, 2);
        analyze(c, 1, &[(0.1, E1)]);
        let old = face(c, 1, 0)["id"].clone();
        c.call(r#"{"op":"remove","ids":[1]}"#).unwrap();
        analyze(c, 2, &[(0.1, E2)]);
        assert_ne!(face(c, 2, 0)["id"], old, "旧编号指向了另一张照片里的脸");
    }
    #[test]
    fn same_name_is_one_person_even_when_hidden() {
        let t = open("p3"); let c = &t.0;
        fill(c, 2);
        analyze(c, 1, &[(0.1, E1)]); analyze(c, 2, &[(0.1, E2)]);
        cluster(c);
        rename(c, who(c, 1), "小林").unwrap();
        // 小林的照片都在废纸篓时, 人物页里看不到他
        c.call(r#"{"op":"mark","ids":[1],"trashed":true}"#).unwrap();
        rename(c, who(c, 2), " 小林 ").unwrap();
        c.call(r#"{"op":"mark","ids":[1],"trashed":false}"#).unwrap();
        assert_eq!(people(c), [(Some("小林".into()), 2)]);
    }
    #[test]
    fn stale_person_is_an_error() {
        let t = open("p4"); let c = &t.0;
        fill(c, 2);
        analyze(c, 1, &[(0.1, E1)]); analyze(c, 2, &[(0.1, E2)]);
        cluster(c);
        let p = who(c, 1);
        rename(c, p, "小林").unwrap();
        assert!(rename(c, 999, "小王").is_err(), "姓名没有保存却不报错");
        assert!(c.call(&json!({"op":"assign_faces","faces":[face(c, 2, 0)["id"]],"person":999}).to_string()).is_err(), "造出了一个空人物");
        assert!(c.call(&json!({"op":"merge_people","from":999,"into":p}).to_string()).is_err());
        // 小林名下没有脸时, 合并到不存在的人物不能把姓名删掉
        c.call(&json!({"op":"remove_from_person","id":p,"ids":[1]}).to_string()).unwrap();
        assert!(c.call(&json!({"op":"merge_people","from":p,"into":999}).to_string()).is_err());
        c.call(&json!({"op":"assign_faces","faces":[face(c, 1, 0)["id"]],"person":p}).to_string()).unwrap();
        assert_eq!(name(c, 1, 0).as_deref(), Some("小林"));
    }
    #[test]
    fn two_named_people_in_one_cluster_share_new_faces() {
        let t = open("p5"); let c = &t.0;
        fill(c, 8);
        // 两人各自成组并命名, 之后中间的脸把两组连成一组
        for i in 1..=3 { analyze(c, i, &[(0.1, &dir(0.0))]); }
        for i in 4..=5 { analyze(c, i, &[(0.1, &dir(0.7))]); }
        cluster(c);
        rename(c, who(c, 1), "小林").unwrap();
        rename(c, who(c, 4), "小王").unwrap();
        analyze(c, 6, &[(0.1, &dir(0.1))]); analyze(c, 7, &[(0.1, &dir(0.6))]);
        c.call(r#"{"op":"cluster","threshold":0.6}"#).unwrap();
        assert_eq!((name(c, 6, 0).as_deref(), name(c, 7, 0).as_deref()), (Some("小林"), Some("小王")));
    }
    #[test]
    fn one_person_appears_once_per_photo() {
        let t = open("p6"); let c = &t.0;
        fill(c, 4);
        // 小林与长得像的人合影多张
        for i in 1..=3 { analyze(c, i, &[(0.1, &dir(0.0)), (0.6, &dir(0.3))]); }
        cluster(c);
        for i in 1..=3 { assert_ne!(face(c, i, 0)["person"], face(c, i, 1)["person"], "照片 {i}"); }
        assert_eq!(people(c), [(None, 3), (None, 3)]);
        let ids = (1..=3).map(|i| face(c, i, 1)["person"].clone()).collect::<Vec<_>>();
        cluster(c);
        assert_eq!((1..=3).map(|i| face(c, i, 1)["person"].clone()).collect::<Vec<_>>(), ids);
        // 已确认的占住名额
        let f = face(c, 1, 0);
        c.call(&json!({"op":"assign_faces","faces":[f["id"]],"name":"小林"}).to_string()).unwrap();
        analyze(c, 4, &[(0.1, &dir(0.0)), (0.6, &dir(0.01))]);
        c.call(&json!({"op":"assign_faces","faces":[face(c, 4, 1)["id"]],"name":"小林"}).to_string()).unwrap();
        cluster(c);
        assert_eq!([name(c, 4, 0), name(c, 4, 1)].iter().flatten().count(), 1);
    }
    #[test]
    fn removing_from_person_covers_hidden_twin() {
        let t = open("p7"); let c = &t.0;
        c.call(PAIR).unwrap();
        analyze(c, 1, &[(0.1, E1)]); analyze(c, 2, &[(0.1, E1)]);
        cluster(c);
        let p = who(c, 1);
        c.call(&json!({"op":"remove_from_person","id":p,"ids":[1],"pairs":true}).to_string()).unwrap();
        assert!(ids(c, Filter { id: p, pairs: true, ..f("person") }).is_empty(), "移出后同名 JPEG 又冒出来");
    }
    fn analyze_with(c: &Catalog, id: i64, model: i64, v: &[f32]) {
        let e = if v.is_empty() { String::new() } else { b64(v) };
        c.call(&json!({"op":"save_analysis","id":id,"model":model,"metrics":{},"faces":[{"rect":[0.1,0.1,0.2,0.3],"quality":0.9,"embedding":e}],"tags":[],"print":""}).to_string()).unwrap();
    }
    fn cluster_with(c: &Catalog, model: i64, threshold: f32) { c.call(&json!({"op":"cluster","threshold":threshold,"model":model}).to_string()).unwrap(); }
    #[test]
    fn switching_to_face_model_keeps_old_groups_apart() {
        let t = open("p8"); let c = &t.0;
        fill(c, 5);
        // 系统特征: 不同的人也有 0.6 的相似度, 按 0.88 分得开
        let (a, b) = ([1.0, 0.0, 0.0], [0.6, 0.8, 0.0]);
        for (i, v) in [(1, a), (2, a), (3, b), (4, b)] { analyze_with(c, i, 0, &v); }
        cluster_with(c, 0, 0.88);
        rename(c, who(c, 1), "小林").unwrap();
        let (p, q) = (who(c, 1), who(c, 3));
        // 放入模型后, 重新分析之前先分了组
        analyze_with(c, 5, 77, &[1.0, 0.0, 0.0]);
        cluster_with(c, 77, 0.45);
        assert_eq!([who(c, 1), who(c, 2), who(c, 3), who(c, 4)], [p, p, q, q], "旧特征按新阈值并成了一个人");
        assert!(![p, q].contains(&who(c, 5)), "不同模型的特征被拿来比较");
    }
    #[test]
    fn removing_face_model_keeps_groups_together() {
        let t = open("p9"); let c = &t.0;
        fill(c, 2);
        // 专用模型: 同一个人 0.6 就算像, 按系统阈值会拆散
        analyze_with(c, 1, 77, &[1.0, 0.0]); analyze_with(c, 2, 77, &[0.6, 0.8]);
        cluster_with(c, 77, 0.45);
        assert_eq!(who(c, 1), who(c, 2));
        cluster_with(c, 0, 0.88);
        assert_eq!(who(c, 1), who(c, 2), "撤掉模型后原来的分组被拆散");
    }
    #[test]
    fn failed_face_model_is_reported_until_reanalysis() {
        let t = open("pa"); let c = &t.0;
        fill(c, 3);
        let stale = |m: i64| c.call(&json!({"op":"stale_faces","model":m}).to_string()).unwrap();
        analyze_with(c, 1, 77, &[1.0, 0.0]);
        analyze_with(c, 2, -1, &[]); // 模型没能载入
        analyze_with(c, 3, 0, &[1.0, 0.0]);
        assert_eq!((stale(77), stale(0)), (json!(2), json!(2)));
        c.call(&json!({"op":"assign_faces","faces":[face(c, 3, 0)["id"]],"name":"小林"}).to_string()).unwrap();
        for i in 2..=3 { analyze_with(c, i, 77, &[1.0, 0.0]); }
        cluster_with(c, 77, 0.45);
        assert_eq!((stale(77), name(c, 3, 0).as_deref()), (json!(0), Some("小林")));
    }
    fn undo(c: &Catalog, state: &Value) -> Value { c.call(&json!({"op":"restore_people","state":state}).to_string()).unwrap() }
    #[test]
    fn people_operations_undo_and_redo() {
        let t = open("pb"); let c = &t.0;
        fill(c, 5);
        for i in 1..=3 { analyze(c, i, &[(0.1, E1)]); }
        for i in 4..=5 { analyze(c, i, &[(0.1, E2)]); }
        cluster(c);
        rename(c, who(c, 1), "小林").unwrap();
        rename(c, who(c, 4), "小王").unwrap();
        let state = || { let mut p: Vec<_> = (1..=5).map(|i| (face(c, i, 0)["person"].as_i64(), name(c, i, 0))).collect(); p.push((Some(people(c).len() as i64), None)); p };
        let start = state();
        let (a, b) = (who(c, 1), who(c, 4));
        let f = |i| face(c, i, 0)["id"].clone();
        for op in [
            json!({"op":"merge_people","from":a,"into":b}),
            json!({"op":"rename_person","id":a,"name":"小王"}),
            json!({"op":"rename_person","id":a,"name":"大林"}),
            json!({"op":"assign_faces","faces":[f(1)],"name":"小张"}),
            json!({"op":"assign_faces","faces":[f(1)],"person":b}),
            json!({"op":"remove_from_person","id":b,"ids":[4,5]}),
        ] {
            let r = c.call(&op.to_string()).unwrap();
            let done = state();
            assert_ne!(done, start, "{op}");
            cluster(c); // 其间后台重新分组
            let redo = undo(c, r.get("before").unwrap_or(&r));
            cluster(c);
            assert_eq!(state(), start, "撤销 {op}");
            let again = undo(c, &redo);
            assert_eq!(state(), done, "重做 {op}");
            undo(c, &again);
            assert_eq!(state(), start, "再撤销 {op}");
        }
    }
    #[test]
    fn undo_survives_reanalysis() {
        let t = open("pc"); let c = &t.0;
        fill(c, 2);
        analyze(c, 1, &[(0.1, E1), (0.6, E2)]); analyze(c, 2, &[(0.1, E2)]);
        cluster(c);
        let person = |x: f64| { let d = c.call(r#"{"op":"detail","id":1}"#).unwrap(); d["faces"].as_array().unwrap().iter().find(|f| (f["rect"][0].as_f64().unwrap() - x).abs() < 0.05).unwrap()["person"].as_i64().unwrap() };
        let (a, b) = (person(0.1), person(0.6));
        rename(c, a, "小林").unwrap();
        rename(c, b, "小王").unwrap();
        let r = c.call(&json!({"op":"merge_people","from":a,"into":b}).to_string()).unwrap();
        // 重新分析后脸的编号全变了, 顺序也反过来
        analyze(c, 1, &[(0.62, E2), (0.12, E1)]);
        undo(c, &r);
        assert_eq!((person(0.1), person(0.6)), (a, b));
        assert_eq!(people(c).len(), 2);
    }
    #[test]
    fn grouping_neither_blocks_nor_overrides_the_user() {
        let t = open("pd"); let c = &t.0;
        fill(c, 4);
        for i in 1..=3 { analyze(c, i, &[(0.1, E1)]); }
        // 计算期间写连接可用: 占着它也能算完
        let faces = { let _busy = c.write.lock().unwrap(); group(&c.read, 0.8, 0).unwrap() };
        // 算的时候用户改了归属、移出了一张, 又新分析了一张
        c.call(&json!({"op":"assign_faces","faces":[face(c, 1, 0)["id"]],"name":"小林"}).to_string()).unwrap();
        c.call(&json!({"op":"assign_faces","faces":[face(c, 2, 0)["id"]]}).to_string()).unwrap();
        analyze(c, 4, &[(0.1, E1)]);
        regroup(&c.write.lock().unwrap(), faces, 0.8).unwrap();
        assert_eq!((name(c, 1, 0).as_deref(), &face(c, 2, 0)["person"], &face(c, 4, 0)["person"]), (Some("小林"), &Value::Null, &Value::Null));
        assert!(face(c, 3, 0)["person"].is_i64());
        cluster(c);
        assert_eq!(who(c, 4), who(c, 3));
    }
}
