//! 自动选图的数据库部分: 取数、给出理由、应用与撤销。挑选算法在 crate::pick。
//!
//! 成对的 RAW 与 JPEG 是一张照片: 用 RAW 的分析结果, 标记两者一起动。
use super::{IN_IDS, R, SKIPPED, UNREACHABLE, ids_json, reconnect, unblob, with_twins};
use crate::cull::{FaceInfo, Metrics, issue, main_faces};
use crate::pick::{Burst, Options, Photo, choose};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
};

/// 照片 a 的分析结果所在的行: 有同名 RAW 的 JPEG/HEIF 用 RAW 的
const LEAD: &str = "CASE WHEN a.raw=1 THEN a.id ELSE coalesce((SELECT min(x.id) FROM assets x WHERE x.stem=a.stem AND x.raw=1 AND x.trashed=a.trashed),a.id) END";

#[derive(Deserialize)]
pub struct Request {
    /// 当前范围里的照片
    ids: Vec<i64>,
    #[serde(flatten)]
    options: Options,
}

#[derive(Deserialize)]
pub struct Apply {
    picks: Vec<i64>,
    /// 用户明确要求时才有: 其余照片标为淘汰
    #[serde(default)]
    rejects: Vec<i64>,
    /// 是否把 picks 标为选中
    flag: bool,
    /// 新相簿的名称
    album: Option<String>,
}

/// 应用时实际改动了什么, 撤销只还原这些
#[derive(Default, Serialize, Deserialize)]
pub struct Applied {
    picked: Vec<i64>,
    rejected: Vec<i64>,
    album: Option<i64>,
    added: Vec<i64>,
}

/// 只读。用独立连接, 不挡住界面查询
pub fn preview(path: &Path, r: &Request) -> R<Value> {
    let mut c = reconnect(path)?;
    c.execute_batch("PRAGMA query_only=ON;")?;
    let tx = c.transaction()?; // 几次查询看到同一时刻的图库
    let mut photos: Vec<Photo> = vec![];
    let mut skipped: Vec<(i64, &str)> = vec![];
    let mut leads: Vec<i64> = vec![];
    {
        let mut at: HashMap<i64, usize> = HashMap::new();
        let mut out: HashMap<i64, usize> = HashMap::new();
        let mut q = tx.prepare(&format!(
            "SELECT s.id,s.lead,r.trashed,r.analyzed,r.taken,r.score,r.issues,r.grp,
               CASE WHEN r.flag<>0 OR r.raw=0 THEN r.flag ELSE coalesce((SELECT t.flag FROM assets t WHERE t.stem=r.stem AND t.raw=0 AND t.trashed=r.trashed AND t.flag<>0 ORDER BY t.flag DESC LIMIT 1),0) END,
               p.v FROM (SELECT a.id,{LEAD} lead FROM assets a WHERE a.id {IN_IDS}) s JOIN assets r ON r.id=s.lead LEFT JOIN prints p ON p.asset=r.id ORDER BY s.id"
        ))?;
        let mut rows = q.query([ids_json(&r.ids)])?;
        while let Some(w) = rows.next()? {
            let (id, lead): (i64, i64) = (w.get(0)?, w.get(1)?);
            // 一对里两张都在范围内时只算 RAW 那张
            if let Some(&k) = at.get(&lead) {
                if id == lead { photos[k].id = id }
                continue;
            }
            if let Some(&k) = out.get(&lead) {
                if id == lead { skipped[k].0 = id }
                continue;
            }
            let flag: i8 = w.get(8)?;
            let state = match (w.get::<_, bool>(2)?, w.get::<_, i64>(3)?) {
                (true, _) => "trashed",
                // 用户已经做了决定的, 没分析过也算数
                (_, 1) => "",
                _ if flag != 0 => "",
                (_, SKIPPED) => "damaged",
                (_, UNREACHABLE) => "unreachable",
                _ => "pending",
            };
            if !state.is_empty() {
                out.insert(lead, skipped.len());
                skipped.push((id, state));
                continue;
            }
            at.insert(lead, photos.len());
            leads.push(lead);
            photos.push(Photo {
                id, taken: w.get(4)?, score: w.get(5)?, issues: w.get::<_, u32>(6)? & !issue::DUPLICATE, group: w.get(7)?, flag,
                print: w.get::<_, Option<Vec<u8>>>(9)?.map(|b| unblob(&b)).unwrap_or_default(), people: vec![],
            });
        }
        // 只在这批照片里露过一两次脸的陌生人不必照顾
        let mut names: HashMap<i64, (bool, Vec<usize>)> = HashMap::new();
        let mut q = tx.prepare(&format!("SELECT DISTINCT f.asset,f.person,p.name IS NOT NULL OR p.pinned=1 FROM faces f JOIN people p ON p.id=f.person WHERE f.asset {IN_IDS} ORDER BY 1,2"))?;
        let mut rows = q.query([ids_json(&leads)])?;
        while let Some(w) = rows.next()? {
            let e = names.entry(w.get(1)?).or_insert((w.get(2)?, vec![]));
            e.1.push(at[&w.get::<_, i64>(0)?]);
        }
        for (p, (named, seen)) in names {
            if named || seen.len() > 2 {
                seen.iter().for_each(|&k| photos[k].people.push(p));
            }
        }
        photos.iter_mut().for_each(|p| p.people.sort());
    }
    let lead: HashMap<i64, i64> = photos.iter().map(|p| p.id).zip(leads).collect();
    let o = choose(&mut photos, &r.options);
    let everyone: HashSet<i64> = photos.iter().filter(|p| p.flag >= 0).flat_map(|p| p.people.iter().copied()).collect();
    let met: HashSet<i64> = o.picks.iter().flat_map(|k| photos[k.at].people.iter().copied()).collect();
    let picks = o.picks.iter().map(|k| {
        let p = &photos[k.at];
        let mut why = vec![];
        if k.kept { why.push("kept") }
        match k.burst { Burst::Best => why.push("best"), Burst::Extra => why.push("extra"), Burst::Single => {} }
        let name = match r.options.people.then(|| k.people.first()).flatten() {
            Some(q) => { why.push("person"); tx.prepare_cached("SELECT name FROM people WHERE id=?")?.query_row([q], |r| r.get::<_, Option<String>>(0)).optional()?.flatten() }
            None => None,
        };
        why.extend(merits(&tx, lead[&p.id], p.issues)?);
        Ok(json!({"id": p.id, "why": why, "person": name}))
    }).collect::<R<Vec<_>>>()?;
    Ok(json!({
        "target": o.target, "picks": picks, "people": met.len(), "everyone": everyone.len(),
        "left": o.left.iter().map(|l| json!({"id": photos[l.at].id, "why": l.why, "like": l.like.map(|k| photos[k].id)})).collect::<Vec<_>>(),
        "skipped": skipped.iter().map(|(id, why)| json!({"id": id, "why": why})).collect::<Vec<_>>(),
    }))
}

/// 照片自身的优点, 只说数据里确实有的
fn merits(c: &Connection, id: i64, issues: u32) -> R<Vec<&'static str>> {
    let m: Option<String> = c.prepare_cached("SELECT metrics FROM assets WHERE id=?")?.query_row([id], |r| r.get(0))?;
    let Some(m) = m.and_then(|m| serde_json::from_str::<Metrics>(&m).ok()) else { return Ok(vec![]) };
    let faces: Vec<FaceInfo> = c
        .prepare_cached("SELECT w,h,eyes,sharp FROM faces WHERE asset=?")?
        .query_map([id], |r| {
            let g = |i| -> R<f32> { Ok(r.get::<_, Option<f32>>(i)?.unwrap_or(0.0)) };
            Ok(FaceInfo { rect: [0.0, 0.0, g(0)?, g(1)?], eyes_open: g(2)?, sharp: g(3)?, ..Default::default() })
        })?
        .collect::<R<_>>()?;
    let main: Vec<_> = main_faces(&faces).collect();
    let mut out = vec![];
    if issues & crate::pick::FLAWED != 0 { out.push("flawed") }
    if issues & crate::cull::issue::EYES_CLOSED != 0 { out.push("closed") }
    if (if main.is_empty() { m.sharp } else { main.iter().map(|f| f.sharp).fold(0.0, f32::max) }) >= 0.5 { out.push("sharp") }
    if !main.is_empty() && main.iter().all(|f| f.eyes_open >= 0.6) { out.push("eyes") }
    if m.aesthetic >= 0.3 { out.push("aesthetic") }
    Ok(out)
}

/// 一对里任何一张已有标记就都不动。返回真正改了的
fn set_flag(c: &Connection, ids: &[i64], flag: i8, analyzed_only: bool) -> R<Vec<i64>> {
    let free: Vec<i64> = c
        .prepare_cached(&format!(
            "SELECT r.id FROM (SELECT DISTINCT {LEAD} lead FROM assets a WHERE a.trashed=0 AND a.id {IN_IDS}) s JOIN assets r ON r.id=s.lead
             WHERE r.flag=0 AND (r.analyzed=1 OR NOT ?2) AND NOT (r.raw=1 AND EXISTS(SELECT 1 FROM assets t WHERE t.stem=r.stem AND t.raw=0 AND t.trashed=0 AND t.flag<>0))"
        ))?
        .query_map(params![ids_json(ids), analyzed_only], |r| r.get(0))?
        .collect::<R<_>>()?;
    let all = with_twins(c, free, true)?;
    c.prepare_cached(&format!("UPDATE assets SET flag=?2 WHERE flag=0 AND id {IN_IDS}"))?.execute(params![ids_json(&all), flag])?;
    Ok(all)
}

pub fn apply(c: &Connection, a: Apply) -> R<Applied> {
    let mut done = Applied::default();
    if a.flag {
        done.picked = set_flag(c, &a.picks, 1, false)?;
    }
    if !a.rejects.is_empty() {
        // 入选的那张即使不打标记, 也不能连带淘汰 (例如一对里的另一张)
        let picks: HashSet<i64> = with_twins(c, a.picks.clone(), true)?.into_iter().collect();
        let rest: Vec<i64> = a.rejects.into_iter().filter(|i| !picks.contains(i)).collect();
        // 没分析过的照片没有依据, 不淘汰
        done.rejected = set_flag(c, &rest, -1, true)?;
    }
    if let Some(name) = a.album.as_deref().map(str::trim).filter(|n| !n.is_empty()) {
        c.execute("INSERT INTO albums(name) VALUES(?)", [name])?;
        let id = c.last_insert_rowid();
        done.added = with_twins(c, a.picks, true)?;
        c.execute("INSERT OR IGNORE INTO album_assets SELECT ?2,id FROM assets WHERE trashed=0 AND id IN (SELECT value FROM json_each(?1))", params![ids_json(&done.added), id])?;
        done.album = Some(id);
    }
    Ok(done)
}

/// 相簿里若有用户后来自己加的照片, 只移出当初放进去的, 相簿留下
pub fn undo(c: &Connection, a: Applied) -> R<()> {
    for (ids, flag) in [(&a.picked, 1), (&a.rejected, -1)] {
        c.prepare_cached(&format!("UPDATE assets SET flag=0 WHERE flag=?2 AND id {IN_IDS}"))?.execute(params![ids_json(ids), flag])?;
    }
    if let Some(id) = a.album {
        c.execute(&format!("DELETE FROM album_assets WHERE album=?2 AND asset {IN_IDS}"), params![ids_json(&a.added), id])?;
        c.execute("DELETE FROM albums WHERE id=?1 AND NOT EXISTS(SELECT 1 FROM album_assets WHERE album=?1)", [id])?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::tests::{Tmp, f, ids, open};
    use super::super::{Catalog, Filter};
    use super::*;

    /// f32 [1,0]、[0,1]
    const A: &str = "AACAPwAAAAA=";
    const B: &str = "AAAAAAAAgD8=";
    fn call(c: &Catalog, v: Value) -> Value { c.call(&v.to_string()).unwrap() }
    /// 每项: 文件名, 时间, 清晰度, 画面特征 (空 = 不分析)
    fn library(items: &[(&str, f64, f32, &str)]) -> Tmp {
        let t = open("pick");
        let list: Vec<_> = items.iter().map(|(n, at, ..)| json!({"path": format!("/p/{n}"), "name": n, "taken": at, "camera": "x", "raw": n.ends_with("RAW")})).collect();
        call(&t.0, json!({"op":"import","items":list}));
        for (i, (_, _, sharp, print)) in items.iter().enumerate().filter(|(_, x)| !x.3.is_empty()) {
            call(&t.0, json!({"op":"save_analysis","id":i + 1,"metrics":{"sharp":sharp,"aesthetic":0.5},"faces":[],"tags":[],"print":print}));
        }
        call(&t.0, json!({"op":"judge","strictness":0.5}));
        t
    }
    fn pick(c: &Catalog, ids: &[i64], n: usize) -> Value { call(c, json!({"op":"choose","ids":ids,"count":n})) }
    fn list(v: &Value) -> Vec<i64> { v.as_array().unwrap().iter().map(|p| p["id"].as_i64().unwrap()).collect() }
    fn flags(c: &Catalog) -> Vec<i8> { c.query(&Filter { ascending: true, sort: "added".into(), ..f("all") }).unwrap().iter().map(|c| c.flag).collect() }

    #[test]
    fn preview_explains_and_writes_nothing() {
        let t = library(&[("1.jpg", 0.0, 0.9, A), ("2.jpg", 0.3, 0.6, A), ("3.jpg", 900.0, 0.8, B), ("4.jpg", 950.0, 0.1, B), ("5.jpg", 990.0, 0.0, ""), ("6.jpg", 991.0, 0.0, ""), ("7.jpg", 992.0, 0.0, "")]);
        let c = &t.0;
        call(c, json!({"op":"skip_analysis","id":6,"missing":true}));
        call(c, json!({"op":"skip_analysis","id":7}));
        let before = flags(c);
        let v = pick(c, &[7, 6, 5, 4, 3, 2, 1, 1, 999], 5);
        assert_eq!((list(&v["picks"]), &v["target"]), (vec![1, 3], &json!(4)));
        assert_eq!(v["picks"][0]["why"], json!(["best", "sharp", "aesthetic"]));
        assert_eq!(v["left"], json!([{"id":2,"why":"burst","like":1}, {"id":4,"why":"flawed","like":3}]));
        assert_eq!(v["skipped"], json!([{"id":5,"why":"pending"}, {"id":6,"why":"unreachable"}, {"id":7,"why":"damaged"}]));
        assert_eq!(flags(c), before);
        // 什么都没分析过
        let v = pick(c, &[5, 6, 7], 2);
        assert!(list(&v["picks"]).is_empty() && list(&v["skipped"]).len() == 3 && v["target"] == 0);
    }
    #[test]
    fn apply_and_undo() {
        let t = library(&[("1.jpg", 0.0, 0.9, A), ("2.jpg", 500.0, 0.8, B), ("3.jpg", 1000.0, 0.8, A), ("4.jpg", 1500.0, 0.8, B), ("5.jpg", 2000.0, 0.8, "")]);
        let c = &t.0;
        call(c, json!({"op":"mark","ids":[2],"flag":-1}));
        call(c, json!({"op":"mark","ids":[3],"flag":1}));
        // 2 手动淘汰、3 手动选中: 都不动。5 没分析过, 不淘汰
        let done = call(c, json!({"op":"apply_picks","picks":[1,2,3],"rejects":[1,3,4,5],"flag":true,"album":" 精选 "}));
        assert_eq!(flags(c), [1, -1, 1, -1, 0]);
        assert_eq!((&done["picked"], &done["rejected"]), (&json!([1]), &json!([4])));
        let album = done["album"].as_i64().unwrap();
        let shown = || ids(c, Filter { id: album, ascending: true, ..f("album") });
        assert_eq!(shown(), [1, 2, 3]);
        assert_eq!(call(c, json!({"op":"albums"}))[0]["name"], "精选");
        let mut undo = done.clone();
        undo["op"] = json!("undo_picks");
        call(c, undo.clone());
        assert_eq!(flags(c), [0, -1, 1, 0, 0]);
        assert_eq!(call(c, json!({"op":"albums"})), json!([]));
        assert_eq!(ids(c, f("all")).len(), 5);
        // 默认不淘汰其余照片; 后来手动放进相簿的照片撤销时保留
        let mut done = call(c, json!({"op":"apply_picks","picks":[1],"flag":false,"album":"x"}));
        assert_eq!(flags(c), [0, -1, 1, 0, 0]);
        call(c, json!({"op":"add_to_album","id":done["album"],"ids":[4]}));
        let id = done["album"].as_i64().unwrap();
        done["op"] = json!("undo_picks");
        call(c, done);
        assert_eq!(ids(c, Filter { id, ..f("album") }), [4]);
    }
    #[test]
    fn pairs_are_one_photo() {
        let t = library(&[("X.RAW", 0.0, 0.9, A), ("X.jpg", 0.0, 0.0, ""), ("Y.RAW", 900.0, 0.8, B), ("Y.jpg", 900.0, 0.0, "")]);
        let c = &t.0;
        let v = pick(c, &[1, 2, 3, 4], 4);
        assert_eq!((list(&v["picks"]), &v["target"], &v["left"], &v["skipped"]), (vec![1, 3], &json!(2), &json!([]), &json!([])));
        // 范围里只有 JPEG: 用 RAW 的分析, 返回范围里的那张
        assert_eq!(list(&pick(c, &[2, 3], 4)["picks"]), [2, 3]);
        let mut done = call(c, json!({"op":"apply_picks","picks":[2],"rejects":[3],"flag":true,"album":"x"}));
        assert_eq!(flags(c), [1, 1, -1, -1]);
        done["op"] = json!("undo_picks");
        call(c, done);
        assert_eq!(flags(c), [0; 4]);
        // 只有 JPEG 上有手动标记: 整对都算用户决定过
        call(c, json!({"op":"mark","ids":[2],"flag":-1}));
        let v = pick(c, &[1, 3], 4);
        assert_eq!((list(&v["picks"]), &v["left"][0]["why"]), (vec![3], &json!("rejected")));
        call(c, json!({"op":"apply_picks","picks":[1],"flag":true}));
        assert_eq!(flags(c), [0, -1, 0, 0]);
        // 入选的是 RAW, 列表里又把同名 JPEG 当作其余: 不会被淘汰
        call(c, json!({"op":"apply_picks","picks":[3],"rejects":[4],"flag":false}));
        assert_eq!(flags(c), [0, -1, 0, 0]);
    }
    #[test]
    fn filters() {
        let t = library(&[("1.jpg", 0.0, 0.6, A), ("2.jpg", 0.3, 0.9, A), ("3.jpg", 900.0, 0.9, B), ("4.jpg", 1900.0, 0.1, B)]);
        let c = &t.0;
        let best = || ids(c, Filter { best: true, ascending: true, ..f("all") });
        assert_eq!(ids(c, Filter { suggestion: 1, ascending: true, ..f("all") }), [2, 3]);
        assert_eq!(ids(c, Filter { suggestion: -1, ascending: true, ..f("all") }), [1, 4]);
        assert_eq!(best(), [2, 3, 4]);
        // 用户选中的那张优先于评分; 已标记的不再算「建议」
        call(c, json!({"op":"mark","ids":[1],"flag":1}));
        assert_eq!(best(), [1, 3, 4]);
        assert_eq!(ids(c, Filter { suggestion: -1, ..f("all") }), [4]);
        // 最佳的不在当前范围里时, 取范围里最好的, 不让整组消失
        assert_eq!(ids(c, Filter { best: true, ascending: true, ..f("unreviewed") }), [2, 3, 4]);
    }
    #[test]
    fn people_are_covered_and_named() {
        let t = library(&[("1.jpg", 0.0, 0.9, A), ("2.jpg", 100.0, 0.9, A), ("3.jpg", 200.0, 0.9, A), ("4.jpg", 300.0, 0.9, A)]);
        let c = &t.0;
        for (id, e) in [(1, A), (2, A), (3, A), (4, B)] {
            let sharp = if id == 4 { 0.5 } else { 0.9 };
            call(c, json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.9},"faces":[{"rect":[0.1,0.1,0.3,0.3],"quality":0.9,"eyes_open":1,"gaze":1,"sharp":sharp,"embedding":e}],"tags":[],"print":""}));
        }
        call(c, json!({"op":"cluster","threshold":0.8}));
        let who = call(c, json!({"op":"detail","id":4}))["faces"][0]["person"].clone();
        // 只出现一次的陌生人不照顾, 起了名字就照顾
        assert_eq!(pick(c, &[1, 2, 3, 4], 2)["everyone"], 1);
        call(c, json!({"op":"rename_person","id":who,"name":"小林"}));
        let v = pick(c, &[1, 2, 3, 4], 2);
        assert_eq!((&v["people"], &v["everyone"]), (&json!(2), &json!(2)));
        let p = v["picks"].as_array().unwrap().iter().find(|p| p["id"] == 4).unwrap();
        assert_eq!((&p["person"], &p["why"]), (&json!("小林"), &json!(["person", "sharp", "eyes"])));
    }
    /// cargo test --release -- --ignored --nocapture choose_speed
    #[test]
    #[ignore]
    fn choose_speed() {
        let t = open("speed");
        let c = &t.0;
        let n = 20_000;
        let items: Vec<_> = (0..n).map(|i| json!({"path":format!("/p/{i}.jpg"),"name":"x","taken":i as f64 * 3.0,"camera":"x"})).collect();
        call(c, json!({"op":"import","items":items}));
        {
            let mut w = c.write.lock().unwrap();
            let tx = w.transaction().unwrap();
            let mut seed = 7u32;
            for i in 1..=n {
                let mut p: Vec<f32> = (0..768).map(|_| { seed = seed.wrapping_mul(1664525).wrapping_add(1013904223); (seed >> 8) as f32 / 16777216.0 }).collect();
                crate::cull::normalize(&mut p);
                tx.execute("UPDATE assets SET analyzed=1,score=?2,metrics='{\"sharp\":0.7}' WHERE id=?1", params![i, (i * 7919 % 1000) as f32 / 1000.0]).unwrap();
                tx.execute("INSERT INTO prints VALUES(?,?)", params![i, super::super::blob(&p)]).unwrap();
            }
            tx.commit().unwrap();
        }
        let all: Vec<i64> = (1..=n).collect();
        for k in [30, 200, 2000] {
            let t = std::time::Instant::now();
            let v = pick(c, &all, k);
            println!("20000 选 {k} (含读库与理由): {} 张, {:.0} ms", list(&v["picks"]).len(), t.elapsed().as_secs_f64() * 1000.0);
        }
    }
}
