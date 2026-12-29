//! 图库数据库 (SQLite, WAL)。
//!
//! 写连接与读连接分离: 后台导入/分析写入时, 界面滚动与筛选不会被锁住。
//! 网格查询只返回定长的 `Cell`, 十万张照片一次查询约 3 MB, 不做 JSON 编解码。
use crate::cull::{self, FaceInfo, Metrics, Shot};
use rusqlite::{Connection, OptionalExtension, params, params_from_iter, types::Value as Sql};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{path::Path, sync::Mutex};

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

/// 编号永不复用: 撤销记录里留着人物编号, 复用会把脸归给后来的另一个人
const NEW_PERSON: &str = "INSERT INTO people(name,id) VALUES(?,1+max(coalesce((SELECT max(id) FROM people),0),(SELECT v FROM meta WHERE k='last_person')))";

/// 图库里是否已有同一个文件, 只是路径大小写不同 (macOS 磁盘通常不分大小写)
fn known_by_other_case(c: &Connection, path: &str) -> R<bool> {
    use std::os::unix::fs::MetadataExt;
    let id = |p: &str| std::fs::metadata(p).ok().map(|m| (m.dev(), m.ino()));
    let lower = path.to_lowercase();
    let near: Vec<String> = c.prepare_cached("SELECT path FROM assets WHERE stem=?1 AND path<>?2")?.query_map([stem(path).as_str(), path], |r| r.get(0))?.collect::<R<_>>()?;
    Ok(near.iter().any(|p| p.to_lowercase() == lower && id(p).is_some() && id(p) == id(path)))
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

/// assets.analyzed 的取值: 0 等待分析, 1 已分析
const SKIPPED: i64 = 2; // 文件损坏或曾导致崩溃, 只在用户要求时重试
const UNREACHABLE: i64 = 3; // 原文件暂时读不到, 之后自动重试

/// 条件「有同名 RAW 的 JPEG/HEIF」
const HIDDEN_TWIN: &str = "(a.raw=0 AND EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=a.trashed))";

/// 相簿、人物、批次里: 只有同名 RAW 也在同一范围时才隐藏 JPEG, 否则这张照片会两头都看不到
fn hidden_twin_in(scope: &str) -> Option<String> {
    let member = match scope {
        "album" => "r.id IN (SELECT asset FROM album_assets WHERE album=?)",
        "person" => "r.id IN (SELECT asset FROM faces WHERE person=?)",
        "batch" => "r.batch=?",
        _ => return None,
    };
    Some(format!("(a.raw=0 AND EXISTS(SELECT 1 FROM assets r WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=a.trashed AND {member}))"))
}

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
    path: std::path::PathBuf,
}

#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Filter {
    /// all favorites picks rejects unreviewed edited trash album person batch group
    pub scope: String,
    pub id: i64,
    pub text: String,
    pub min_rating: u8,
    pub tag: String,
    /// raw / other / 空
    pub kind: String,
    /// 只看含任一问题位的照片
    pub issues: u32,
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
    Edit { id: i64 },
    Pending { limit: u32 },
    SaveAnalysis { id: i64, metrics: Metrics, faces: Vec<FaceInfo>, tags: Vec<(String, f32)>, print: String },
    /// 分析失败也要标记, 否则会无限重试。missing: 原文件暂时读不到, 读得到后由 Requeue 重来
    SkipAnalysis { id: i64, #[serde(default)] missing: bool },
    /// 曾经读不到原文件的照片
    Unreachable,
    Requeue { ids: Vec<i64> },
    ResetAnalysis,
    Judge { strictness: f32 },
    AcceptSuggestions { ids: Vec<i64> },
    Cluster { threshold: f32 },
    People { #[serde(default)] pairs: bool },
    RenamePerson { id: i64, name: String },
    MergePeople { from: i64, into: i64 },
    /// 指定这些脸是谁。person 与 name 都为空 = 不属于任何人物
    AssignFaces { faces: Vec<i64>, person: Option<i64>, name: Option<String> },
    /// 这些照片里的脸不是此人。返回移出的脸, 供撤销
    RemoveFromPerson { id: i64, ids: Vec<i64>, #[serde(default)] pairs: bool },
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

fn connect(path: &Path) -> R<Connection> {
    let c = Connection::open(path)?;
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
        let r = connect(path)?;
        r.execute_batch("PRAGMA query_only=ON;")?;
        Ok(Catalog { write: Mutex::new(w), read: Mutex::new(r), path: path.into() })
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
        if !f.tag.is_empty() {
            q += " AND a.id IN (SELECT asset FROM tags WHERE tag=?)";
            args.push(f.tag.clone().into());
        }
        for w in f.text.split_whitespace() {
            q += " AND (a.name LIKE ? ESCAPE '\\' OR a.camera LIKE ? ESCAPE '\\' OR a.lens LIKE ? ESCAPE '\\' OR a.id IN (SELECT asset FROM tags WHERE tag LIKE ? ESCAPE '\\') OR a.id IN (SELECT f.asset FROM faces f JOIN people p ON p.id=f.person WHERE p.name LIKE ? ESCAPE '\\'))";
            let p = format!("%{}%", w.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
            args.extend(std::iter::repeat_n(Sql::from(p), 5));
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
        rows.collect()
    }

    pub fn call(&self, request: &str) -> Result<Value, String> {
        let op: Op = serde_json::from_str(request).map_err(|e| format!("请求格式错误: {e}"))?;
        self.run(op).map_err(|e| format!("数据库错误: {e}"))
    }

    fn run(&self, op: Op) -> R<Value> {
        let read_only = matches!(op, Op::Detail { .. } | Op::Edit { .. } | Op::Pending { .. } | Op::People { .. } | Op::Albums { .. } | Op::Check | Op::Unreachable | Op::Tags { .. } | Op::Paths | Op::Twins { .. } | Op::Counts { .. });
        if read_only {
            return read(&self.read.lock().unwrap(), op);
        }
        if let Op::Backup { to } = &op {
            // 用独立连接, 备份期间不挡住界面查询与写入
            let part = format!("{to}.part");
            let _ = std::fs::remove_file(&part);
            connect(&self.path)?.execute("VACUUM INTO ?", [&part])?;
            std::fs::rename(&part, to).map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))?;
            return Ok(json!(null));
        }
        if let Op::Compact = op {
            self.write.lock().unwrap().execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM; PRAGMA optimize;")?;
            return Ok(json!(null));
        }
        let mut c = self.write.lock().unwrap();
        let tx = c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let v = write(&tx, op)?;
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
            &format!("SELECT p.id,p.name,count(DISTINCT {}) n,(SELECT g.asset||'|'||g.x||'|'||g.y||'|'||g.w||'|'||g.h FROM faces g JOIN assets a ON a.id=g.asset WHERE g.person=p.id AND a.trashed=0 ORDER BY g.quality DESC LIMIT 1) \
             FROM people p JOIN faces f ON f.person=p.id JOIN assets b ON b.id=f.asset AND b.trashed=0 GROUP BY p.id HAVING n>1 OR p.name IS NOT NULL OR p.pinned=1 ORDER BY p.name IS NULL, n DESC",
                if pairs { "CASE WHEN b.raw=0 THEN coalesce((SELECT min(r.id) FROM assets r JOIN faces h ON h.asset=r.id AND h.person=p.id WHERE r.stem=b.stem AND r.raw=1 AND r.trashed=0),b.id) ELSE b.id END" } else { "b.id" }), &[], &|r| {
                let cover: Vec<f64> = r.get::<_, Option<String>>(3)?.unwrap_or_default().split('|').filter_map(|s| s.parse().ok()).collect();
                Ok(json!({"id":r.get::<_,i64>(0)?,"name":r.get::<_,Option<String>>(1)?,"count":r.get::<_,i64>(2)?,"asset":cover.first().map(|v|*v as i64).unwrap_or(0),"rect":cover.get(1..).unwrap_or(&[])}))
            })?,
        Op::Albums { pairs } => list(
            &format!("SELECT id,name,(SELECT count(*) FROM album_assets x JOIN assets a ON a.id=x.asset WHERE x.album=albums.id AND a.trashed=0{}) FROM albums ORDER BY name COLLATE NOCASE",
                if pairs { " AND NOT (a.raw=0 AND EXISTS(SELECT 1 FROM assets r JOIN album_assets y ON y.asset=r.id AND y.album=x.album WHERE r.stem=a.stem AND r.raw=1 AND r.trashed=0))" } else { "" }), &[], &|r| Ok(json!({"id":r.get::<_,i64>(0)?,"name":r.get::<_,String>(1)?,"count":r.get::<_,i64>(2)?})))?,
        Op::Unreachable => list("SELECT id,path,raw FROM assets WHERE analyzed=? AND trashed=0", &[&UNREACHABLE], &|r| Ok(json!({"id":r.get::<_,i64>(0)?,"path":r.get::<_,String>(1)?,"raw":r.get::<_,bool>(2)?})))?,
        Op::Check => {
            let m: String = c.query_row("PRAGMA quick_check(1)", [], |r| r.get(0))?;
            if m == "ok" { Value::Null } else { json!(m) }
        }
        Op::Tags { limit } => list("SELECT tag,count(*) n FROM tags t JOIN assets a ON a.id=t.asset WHERE a.trashed=0 GROUP BY tag ORDER BY n DESC LIMIT ?", &[&limit], &|r| Ok(json!({"tag":r.get::<_,String>(0)?,"count":r.get::<_,i64>(1)?})))?,
        Op::Paths => {
            let mut q = c.prepare_cached("SELECT id,path,name,size,mtime,taken FROM assets")?;
            let v = q.query_map([], |r| Ok(json!({"id": r.get::<_, i64>(0)?, "path": r.get::<_, String>(1)?, "name": r.get::<_, String>(2)?, "size": r.get::<_, i64>(3)?, "mtime": r.get::<_, f64>(4)?, "taken": r.get::<_, f64>(5)?})))?;
            json!(v.collect::<R<Vec<_>>>()?)
        }
        Op::Twins { ids } => json!(with_twins(c, ids, true)?),
        Op::Counts { pairs } => c
            .prepare_cached(&format!("SELECT total(trashed=0),total(trashed=0 AND favorite),total(trashed=0 AND flag=1),total(trashed=0 AND flag=-1),total(trashed=0 AND flag=0),total(trashed=0 AND edit IS NOT NULL),total(trashed),total(trashed=0 AND analyzed=0 AND NOT {HIDDEN_TWIN}),max(batch) FROM assets a{}", if pairs { format!(" WHERE NOT {HIDDEN_TWIN}") } else { String::new() }))?
            .query_row([], |r| {
                let g = |i| -> R<i64> { Ok(r.get::<_, f64>(i)? as i64) };
                Ok(json!({"all":g(0)?,"favorites":g(1)?,"picks":g(2)?,"rejects":g(3)?,"unreviewed":g(4)?,"edited":g(5)?,"trash":g(6)?,"pending":g(7)?,"last_batch":r.get::<_,Option<i64>>(8)?.unwrap_or(0)}))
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
            let mut n = 0;
            for i in &items {
                if known_by_other_case(c, &i.path)? {
                    continue;
                }
                let k = ins.execute(params![i.path, i.name, i.size, i.mtime, i.taken, i.width, i.height, i.camera, i.lens, i.iso, i.aperture, i.shutter, i.focal, i.raw, batch, stem(&i.path), id + 1])?;
                id += k as i64;
                n += k;
            }
            split_strangers(c)?;
            json!({"added": n, "skipped": items.len() - n, "batch": batch})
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
        Op::SaveAnalysis { id, metrics, faces, tags, print } => {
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
                exec("INSERT INTO faces(asset,x,y,w,h,quality,eyes,gaze,sharp,v,id) VALUES(?,?,?,?,?,?,?,?,?,?,1+max(coalesce((SELECT max(id) FROM faces),0),(SELECT v FROM meta WHERE k='last_face')))", &[&id, &f.rect[0], &f.rect[1], &f.rect[2], &f.rect[3], &f.quality, &f.eyes_open, &f.gaze, &f.sharp, &(!e.is_empty()).then(|| blob(&e))])?;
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
        Op::Cluster { threshold } => {
            let rows: Vec<(i64, Vec<f32>, f32, Option<i64>, bool, bool)> = c
                .prepare_cached("SELECT f.id,f.v,f.quality,f.person,p.name IS NOT NULL OR p.pinned IS 1,f.fixed FROM faces f LEFT JOIN people p ON p.id=f.person WHERE f.v IS NOT NULL AND NOT (f.fixed=1 AND f.person IS NULL)")?
                .query_map([], |r| Ok((r.get(0)?, unblob(&r.get::<_, Vec<u8>>(1)?), r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)))?
                .collect::<R<_>>()?;
            let emb: Vec<_> = rows.iter().map(|r| r.1.clone()).collect();
            let q: Vec<_> = rows.iter().map(|r| r.2).collect();
            let labels = cull::cluster(&emb, &q, threshold);
            // 已命名或手动合并的人物按多数票继承到新类, 重新聚类不丢名字。
            // 逐张改过的脸不投票: 它本来就与周围不同, 否则会把整组都带过去
            let mut votes: std::collections::HashMap<usize, std::collections::HashMap<i64, usize>> = Default::default();
            for (r, &l) in rows.iter().zip(&labels) {
                if let (Some(p), true, false) = (r.3, r.4, r.5) {
                    *votes.entry(l).or_default().entry(p).or_default() += 1;
                }
            }
            let mut target: std::collections::HashMap<usize, i64> = votes.iter().map(|(l, v)| (*l, *v.iter().max_by_key(|(id, n)| (**n, -**id)).unwrap().0)).collect();
            exec("UPDATE faces SET person=NULL WHERE v IS NOT NULL AND fixed=0 AND person NOT IN (SELECT id FROM people WHERE name IS NOT NULL OR pinned=1)", &[])?;
            // 未命名人物也尽量沿用原编号: 正打开着的人物页不会因重新分组变空
            let mut old: std::collections::HashMap<(usize, i64), usize> = Default::default();
            for (r, &l) in rows.iter().zip(&labels) {
                if let (Some(p), false, false) = (r.3, r.4, r.5) {
                    *old.entry((l, p)).or_default() += 1;
                }
            }
            let mut old: Vec<_> = old.into_iter().collect();
            old.sort_by_key(|((l, p), n)| (std::cmp::Reverse(*n), *p, *l));
            let mut used: std::collections::HashSet<i64> = target.values().copied().collect();
            for ((l, p), _) in old {
                if !target.contains_key(&l) && used.insert(p) {
                    target.insert(l, p);
                }
            }
            for (r, &l) in rows.iter().zip(&labels) {
                if r.4 || r.5 {
                    continue; // 用户确认过的归属不动
                }
                let p = match target.get(&l) {
                    Some(p) => *p,
                    None => {
                        exec(NEW_PERSON, &[&None::<String>])?;
                        *target.entry(l).or_insert(c.last_insert_rowid())
                    }
                };
                exec("UPDATE faces SET person=?2 WHERE id=?1", &[&r.0, &p])?;
            }
            exec("DELETE FROM people WHERE name IS NULL AND id NOT IN (SELECT person FROM faces WHERE person IS NOT NULL)", &[])?;
            json!(target.len())
        }
        Op::RenamePerson { id, name } => json!(exec("UPDATE people SET name=nullif(trim(?2),'') WHERE id=?1", &[&id, &name])?),
        Op::MergePeople { from, into } => {
            if from != into {
                exec("UPDATE faces SET person=?2 WHERE person=?1", &[&from, &into])?;
                exec("UPDATE people SET name=coalesce(name,(SELECT name FROM people WHERE id=?1)),pinned=1 WHERE id=?2", &[&from, &into])?;
                exec("DELETE FROM people WHERE id=?", &[&from])?;
            }
            json!(null)
        }
        Op::AssignFaces { faces, person, name } => {
            let name = name.map(|n| n.trim().to_string()).filter(|n| !n.is_empty());
            let person = match (person, name) {
                (Some(p), _) => {
                    // 撤销时原来的未命名人物可能已在重新分组后消失
                    exec("INSERT OR IGNORE INTO people(id) VALUES(?)", &[&p])?;
                    Some(p)
                }
                // 已有同名人物就归给他, 不另建一个
                (None, Some(n)) => Some(match c.query_row("SELECT id FROM people WHERE name=? ORDER BY id LIMIT 1", [&n], |r| r.get(0)).optional()? {
                    Some(id) => id,
                    None => {
                        exec(NEW_PERSON, &[&n])?;
                        c.last_insert_rowid()
                    }
                }),
                (None, None) => None,
            };
            exec(&format!("UPDATE faces SET person=?2,fixed=1 WHERE id {IN_IDS}"), &[&ids_json(&faces), &person])?;
            exec("UPDATE people SET pinned=1 WHERE id=?", &[&person])?;
            json!(person)
        }
        Op::RemoveFromPerson { id, ids, pairs } => {
            let j = ids_json(&with_twins(c, ids, pairs)?);
            let faces: Vec<i64> = c.prepare_cached(&format!("SELECT id FROM faces WHERE person=?2 AND asset {IN_IDS}"))?.query_map(params![j, id], |r| r.get(0))?.collect::<R<_>>()?;
            exec("UPDATE faces SET person=NULL,fixed=1 WHERE id IN (SELECT value FROM json_each(?1))", &[&ids_json(&faces)])?;
            json!(faces)
        }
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
    struct Tmp(Catalog, std::path::PathBuf);
    impl Drop for Tmp { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.1); } }
    fn open(tag: &str) -> Tmp {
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
    fn ids(c: &Catalog, f: Filter) -> Vec<i64> { c.query(&f).unwrap().iter().map(|c| c.id).collect() }
    fn f(scope: &str) -> Filter { Filter { scope: scope.into(), ..Default::default() } }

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
        let out = c.call(&json!({"op":"remove_from_person","id":p,"ids":[5]}).to_string()).unwrap();
        cluster(c);
        analyze(c, 5, &[(0.11, E1)]);
        cluster(c);
        assert_eq!((people(c), face(c, 5, 0)["person"].clone(), out.as_array().unwrap().len()), (vec![(None, 4)], Value::Null, 1));
        // 改成新人物: 只动这一张, 不把同组其他照片带走
        let q = c.call(&json!({"op":"assign_faces","faces":[face(c, 4, 0)["id"]],"name":" 小王 "}).to_string()).unwrap();
        cluster(c);
        assert_eq!(people(c), [(Some("小王".into()), 1), (None, 3)]);
        // 同名归到同一人; 撤销移出
        assert_eq!(c.call(&json!({"op":"assign_faces","faces":[face(c, 5, 0)["id"]],"name":"小王"}).to_string()).unwrap(), q);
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
        let q = c.call(&json!({"op":"assign_faces","faces":[face(c, 2, 0)["id"]],"name":"小林"}).to_string()).unwrap().as_i64().unwrap();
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
}
