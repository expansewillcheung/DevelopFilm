//! 相簿、人物、废纸篓: 只经由公开接口 (call 与 query), 按界面上看得到的结果断言
use dfcore::catalog::{Catalog, Filter};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};

struct Lib(Catalog, std::path::PathBuf);
impl Drop for Lib { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.1); } }

/// f32 [1,0] 与 [0,1] 的 base64: 两个不同的人
const E1: &str = "AACAPwAAAAA=";
const E2: &str = "AAAAAAAAgD8=";

impl Lib {
    fn new() -> Lib {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let d = std::env::temp_dir().join(format!("dfops-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(&d).unwrap();
        Lib(Catalog::open(&d.join("c.db")).unwrap(), d)
    }
    /// 编号 1...n 的 JPEG, 拍摄时间递增
    fn with(n: usize) -> Lib {
        let l = Lib::new();
        let items: Vec<_> = (1..=n).map(|i| json!({"path":format!("/p/{i}.jpg"),"name":format!("{i}.jpg"),"taken":i as f64 * 1000.0})).collect();
        l.call(json!({"op":"import","items":items}));
        l
    }
    /// 1 = X.CR3, 2 = X.JPG, 3 = 无关的一张
    fn pair() -> Lib {
        let l = Lib::new();
        l.call(json!({"op":"import","items":[{"path":"/a/X.CR3","name":"X.CR3","raw":true},{"path":"/a/X.JPG","name":"X.JPG"},{"path":"/a/Y.JPG","name":"Y.JPG"}]}));
        l
    }
    fn call(&self, r: Value) -> Value { self.0.call(&r.to_string()).unwrap_or_else(|e| panic!("{r}: {e}")) }
    fn id(&self, r: Value) -> i64 { self.call(r).as_i64().unwrap() }

    fn show(&self, f: Filter) -> Vec<i64> {
        let mut v: Vec<_> = self.0.query(&f).unwrap().iter().map(|c| c.id).collect();
        v.sort();
        v
    }
    fn scope(&self, s: &str, id: i64) -> Vec<i64> { self.show(Filter { scope: s.into(), id, pairs: true, ..Default::default() }) }
    fn split(&self, s: &str, id: i64) -> Vec<i64> { self.show(Filter { scope: s.into(), id, ..Default::default() }) }
    fn counts(&self) -> Value { self.call(json!({"op":"counts","pairs":true})) }

    fn album(&self, name: &str, ids: &[i64]) -> i64 {
        let a = self.id(json!({"op":"create_album","name":name}));
        self.call(json!({"op":"add_to_album","id":a,"ids":ids}));
        a
    }
    fn albums(&self, pairs: bool) -> Vec<(String, i64)> {
        self.call(json!({"op":"albums","pairs":pairs})).as_array().unwrap().iter().map(|a| (a["name"].as_str().unwrap().into(), a["count"].as_i64().unwrap())).collect()
    }
    fn trash(&self, ids: &[i64], on: bool) { self.call(json!({"op":"mark","ids":ids,"trashed":on,"pairs":true})); }

    /// 每张照片一张脸
    fn face(&self, id: i64, e: &str, quality: f32) {
        self.call(json!({"op":"save_analysis","id":id,"metrics":{"sharp":0.8,"aesthetic":0.5},"tags":[["portrait",0.9]],"print":"",
            "faces":[{"rect":[0.1,0.1,0.2,0.3],"quality":quality,"eyes_open":1,"gaze":1,"sharp":0.9,"embedding":e}]}));
    }
    fn cluster(&self) { self.call(json!({"op":"cluster","threshold":0.8})); }
    /// 1、2 是甲, 3、4 是乙; 返回两人的编号
    fn two_people() -> (Lib, i64, i64) {
        let l = Lib::with(6);
        for (i, e) in [(1, E1), (2, E1), (3, E2), (4, E2)] { l.face(i, e, 0.9); }
        l.cluster();
        let (a, b) = (l.person_of(1), l.person_of(3));
        (l, a, b)
    }
    fn first_face(&self, id: i64) -> Value { self.call(json!({"op":"detail","id":id}))["faces"][0].clone() }
    fn person_of(&self, id: i64) -> i64 { self.first_face(id)["person"].as_i64().unwrap() }
    fn rename(&self, p: i64, name: &str) { self.call(json!({"op":"rename_person","id":p,"name":name})); }
    fn merge(&self, from: i64, into: i64) { self.call(json!({"op":"merge_people","from":from,"into":into})); }
    fn people(&self) -> Vec<(Option<String>, i64)> {
        let mut v: Vec<_> = self.call(json!({"op":"people","pairs":true})).as_array().unwrap().iter().map(|p| (p["name"].as_str().map(Into::into), p["count"].as_i64().unwrap())).collect();
        v.sort();
        v
    }
}
fn named(n: &str, count: i64) -> (Option<String>, i64) { (Some(n.into()), count) }

// ---- 相簿 ----

#[test]
fn album_names_are_kept_verbatim() {
    let l = Lib::with(1);
    let names = ["婚礼 2026", "O'Brien \"最佳\"", "👨‍👩‍👧 家", "'); DROP TABLE albums;--", "a\\b%_"];
    for n in names { l.album(n, &[1]); }
    let mut got: Vec<_> = l.albums(true).into_iter().map(|a| a.0).collect();
    let mut want: Vec<_> = names.map(String::from).into();
    (got.sort(), want.sort());
    assert_eq!(got, want);
    let a = l.album("旧", &[1]);
    l.call(json!({"op":"rename_album","id":a,"name":"新'\"🎞"}));
    let all = l.albums(true);
    assert!(all.contains(&("新'\"🎞".into(), 1)) && !all.iter().any(|x| x.0 == "旧"));
}

#[test]
fn deleting_album_keeps_photos_and_other_albums() {
    let l = Lib::with(3);
    let a = l.album("甲", &[1, 2]);
    let b = l.album("乙", &[2, 3]);
    l.call(json!({"op":"delete_album","id":a}));
    assert_eq!(l.albums(true), [("乙".into(), 2)]);
    assert_eq!((l.scope("all", 0), l.scope("album", a), l.scope("album", b)), (vec![1, 2, 3], vec![], vec![2, 3]));
}

#[test]
fn adding_again_does_not_count_twice() {
    let l = Lib::with(3);
    let a = l.album("甲", &[1, 2]);
    l.call(json!({"op":"add_to_album","id":a,"ids":[2,3,3]}));
    assert_eq!((l.albums(true), l.scope("album", a)), (vec![("甲".into(), 3)], vec![1, 2, 3]));
    // 移出不在其中的照片没有影响, 也不影响别的相簿
    let b = l.album("乙", &[1]);
    l.call(json!({"op":"remove_from_album","id":b,"ids":[2,3]}));
    l.call(json!({"op":"remove_from_album","id":a,"ids":[1]}));
    assert_eq!((l.scope("album", a), l.scope("album", b)), (vec![2, 3], vec![1]));
}

#[test]
fn adding_to_deleted_album_is_an_error() {
    let l = Lib::with(1);
    let a = l.album("甲", &[]);
    l.call(json!({"op":"delete_album","id":a}));
    assert!(l.0.call(&json!({"op":"add_to_album","id":a,"ids":[1]}).to_string()).is_err());
    assert!(l.albums(true).is_empty());
}

#[test]
fn album_follows_trash_and_removal() {
    let l = Lib::with(3);
    let a = l.album("甲", &[1, 2, 3]);
    l.trash(&[1, 2], true);
    assert_eq!((l.albums(true)[0].1, l.scope("album", a)), (1, vec![3]));
    l.trash(&[1], false);
    assert_eq!((l.albums(true)[0].1, l.scope("album", a)), (2, vec![1, 3]));
    l.call(json!({"op":"remove","ids":[2,3]}));
    assert_eq!((l.albums(true)[0].1, l.scope("album", a)), (1, vec![1]));
    // 重新导入同一个文件是新照片, 不会带着旧的相簿归属
    l.call(json!({"op":"import","items":[{"path":"/p/3.jpg","name":"3.jpg"}]}));
    assert_eq!((l.albums(true)[0].1, l.scope("all", 0).len()), (1, 2));
}

#[test]
fn album_counts_pair_once() {
    let l = Lib::pair();
    let a = l.album("甲", &[1, 2, 3]);
    assert_eq!((l.albums(true)[0].1, l.scope("album", a)), (2, vec![1, 3]));
    assert_eq!((l.albums(false)[0].1, l.split("album", a)), (3, vec![1, 2, 3]));
    // 只有 RAW 在废纸篓时, JPEG 要显示出来
    l.call(json!({"op":"mark","ids":[1],"trashed":true}));
    assert_eq!((l.albums(true)[0].1, l.scope("album", a)), (2, vec![2, 3]));
}

#[test]
fn album_combines_with_other_filters() {
    let l = Lib::with(4);
    let a = l.album("甲", &[1, 2, 3]);
    l.call(json!({"op":"mark","ids":[2,3,4],"rating":4}));
    assert_eq!(l.show(Filter { scope: "album".into(), id: a, min_rating: 4, pairs: true, ..Default::default() }), [2, 3]);
    assert_eq!(l.show(Filter { scope: "album".into(), id: a, min_rating: 4, text: "3".into(), pairs: true, ..Default::default() }), [3]);
}

// ---- 人物 ----

#[test]
fn person_name_is_trimmed_and_can_be_cleared() {
    let (l, a, _) = Lib::two_people();
    l.rename(a, "  小林 ");
    assert_eq!(l.people(), [(None, 2), named("小林", 2)]);
    l.rename(a, "O'Neil 👩");
    assert_eq!(l.people(), [(None, 2), named("O'Neil 👩", 2)]);
    l.rename(a, "   ");
    assert_eq!(l.people(), [(None, 2), (None, 2)]);
    l.cluster();
    assert_eq!(l.people(), [(None, 2), (None, 2)]);
}

/// 合并后的名字与张数, 重新分组、重新分析之后都不变
#[test]
fn merged_people_stay_merged() {
    for (from, into, want) in [("小林", "", "小林"), ("", "小王", "小王"), ("小林", "小王", "小王")] {
        let (l, a, b) = Lib::two_people();
        (l.rename(a, from), l.rename(b, into));
        l.merge(a, b);
        let check = |when: &str| {
            assert_eq!(l.people(), [named(want, 4)], "「{from}」→「{into}」{when}");
            assert_eq!(l.scope("person", b), [1, 2, 3, 4], "「{from}」→「{into}」{when}");
        };
        check("合并");
        l.cluster();
        check("重新分组");
        l.call(json!({"op":"reset_analysis"}));
        for (i, e) in [(1, E1), (2, E1), (3, E2), (4, E2)] { l.face(i, e, 0.9); }
        l.cluster();
        check("重新分析");
        // 新照片里长得像任一方的都归到合并后的人
        (l.face(5, E1, 0.9), l.face(6, E2, 0.9));
        l.cluster();
        assert_eq!(l.people(), [named(want, 6)]);
    }
}

#[test]
fn merging_into_self_changes_nothing() {
    let (l, a, _) = Lib::two_people();
    l.rename(a, "小林");
    l.merge(a, a);
    assert_eq!((l.people(), l.scope("person", a)), (vec![(None, 2), named("小林", 2)], vec![1, 2]));
}

#[test]
fn merging_into_missing_person_loses_nothing() {
    let (l, a, _) = Lib::two_people();
    l.rename(a, "小林");
    assert!(l.0.call(&json!({"op":"merge_people","from":a,"into":9999}).to_string()).is_err());
    assert_eq!(l.scope("person", a), [1, 2]);
    assert!(l.people().contains(&named("小林", 2)));
}

/// 两人同在一张照片里, 合并后这张只算一次
#[test]
fn photo_with_both_faces_counts_once_after_merge() {
    let (l, a, b) = Lib::two_people();
    let f = |x: f32, e: &str| json!({"rect":[x,0.1,0.2,0.3],"quality":0.9,"eyes_open":1,"gaze":1,"sharp":0.9,"embedding":e});
    l.call(json!({"op":"save_analysis","id":5,"metrics":{},"tags":[],"print":"","faces":[f(0.1, E1), f(0.6, E2)]}));
    l.cluster();
    assert_eq!(l.people(), [(None, 3), (None, 3)]);
    l.merge(a, b);
    assert_eq!((l.people(), l.scope("person", b).len()), (vec![(None, 5)], 5));
}

#[test]
fn person_count_and_cover_skip_trash() {
    let l = Lib::with(3);
    for (i, q) in [(1, 0.5), (2, 0.9), (3, 0.7)] { l.face(i, E1, q); }
    l.cluster();
    let p = l.person_of(1);
    l.rename(p, "小林");
    let cover = || l.call(json!({"op":"people"}))[0]["asset"].as_i64().unwrap();
    assert_eq!(cover(), 2, "质量最好的脸作封面");
    l.trash(&[2], true);
    assert_eq!((l.people(), cover(), l.scope("person", p)), (vec![named("小林", 2)], 3, vec![1, 3]));
    l.trash(&[1, 3], true);
    assert!(l.people().is_empty());
    l.cluster();
    l.trash(&[1, 2, 3], false);
    assert_eq!((l.people(), cover()), (vec![named("小林", 3)], 2));
}

#[test]
fn person_disappears_after_photos_are_deleted() {
    let (l, a, b) = Lib::two_people();
    (l.rename(a, "小林"), l.rename(b, "小王"));
    l.call(json!({"op":"remove","ids":[1,2]}));
    assert_eq!(l.people(), [named("小王", 2)]);
    l.cluster();
    assert_eq!((l.people(), l.scope("person", a)), (vec![named("小王", 2)], vec![]));
}

#[test]
fn naming_a_face_prefers_the_visible_person() {
    let (l, a, b) = Lib::two_people();
    l.rename(a, "小林");
    l.call(json!({"op":"remove","ids":[1,2]}));
    l.rename(b, "小林");
    l.face(5, E1, 0.9);
    l.call(json!({"op":"assign_faces","faces":[l.first_face(5)["id"]],"name":"小林"}));
    assert_eq!(l.people(), [named("小林", 3)]);
}

#[test]
fn undoing_removal_never_hits_another_person() {
    let (l, a, b) = Lib::two_people();
    let (p, photos) = if a > b { (a, [1, 2]) } else { (b, [3, 4]) };
    let faces = l.call(json!({"op":"remove_from_person","id":p,"ids":photos}));
    l.cluster();
    // 之后又认出一个新人物, [-1,0] 与前两人都不像
    for i in [5, 6] { l.face(i, "AACAvwAAAAA=", 0.9); }
    l.cluster();
    l.call(json!({"op":"restore_people","state":faces}));
    assert_ne!(l.person_of(photos[0]), l.person_of(5));
}

// ---- 废纸篓 ----

#[test]
fn trashed_photos_leave_every_view_and_come_back_marked() {
    let l = Lib::with(3);
    l.face(1, E1, 0.9);
    l.call(json!({"op":"mark","ids":[1],"rating":4,"flag":1,"favorite":true}));
    l.call(json!({"op":"mark","ids":[2],"flag":-1}));
    l.call(json!({"op":"save_edit","ids":[1],"edit":"{\"exposure\":1}"}));
    let views = || ["all", "favorites", "picks", "rejects", "unreviewed", "edited", "trash"].map(|s| (l.scope(s, 0), l.counts()[s].as_i64().unwrap()));
    let tagged = || l.show(Filter { scope: "all".into(), tag: "portrait".into(), ..Default::default() }).len();
    let before = views();
    assert_eq!(before.clone().map(|v| v.0), [vec![1, 2, 3], vec![1], vec![1], vec![2], vec![3], vec![1], vec![]]);
    l.trash(&[1, 2], true);
    let v = views();
    assert_eq!(v.clone().map(|v| v.0), [vec![3], vec![], vec![], vec![], vec![3], vec![], vec![1, 2]]);
    for (ids, n) in v { assert_eq!(ids.len() as i64, n); }
    assert_eq!((tagged(), l.call(json!({"op":"tags","limit":9}))), (0, json!([])));
    l.trash(&[1, 2], false);
    assert_eq!((views(), tagged()), (before, 1));
    let c = l.0.query(&Filter { scope: "picks".into(), ..Default::default() }).unwrap()[0];
    assert_eq!((c.id, c.rating, c.flag), (1, 4, 1));
}

#[test]
fn pair_enters_and_leaves_trash_as_one() {
    let l = Lib::pair();
    l.trash(&[1], true);
    assert_eq!((l.scope("trash", 0), l.split("trash", 0), l.scope("all", 0)), (vec![1], vec![1, 2], vec![3]));
    assert_eq!((l.counts()["trash"].clone(), l.counts()["all"].clone()), (json!(1), json!(1)));
    l.trash(&[1], false);
    assert_eq!((l.scope("trash", 0), l.split("all", 0)), (vec![], vec![1, 2, 3]));
}

#[test]
fn trashed_photos_wait_for_analysis_until_restored() {
    let l = Lib::with(2);
    l.trash(&[1], true);
    let todo = || l.call(json!({"op":"pending","limit":9})).as_array().unwrap().iter().map(|v| v["id"].as_i64().unwrap()).collect::<Vec<_>>();
    assert_eq!((todo(), l.counts()["pending"].clone()), (vec![2], json!(1)));
    l.trash(&[1], false);
    assert_eq!((todo(), l.counts()["pending"].clone()), (vec![1, 2], json!(2)));
}

#[test]
fn deleting_leaves_the_rest_of_trash() {
    let l = Lib::with(3);
    l.trash(&[1, 2], true);
    assert_eq!(l.call(json!({"op":"remove","ids":[1]})), json!(["/p/1.jpg"]));
    assert_eq!((l.scope("trash", 0), l.scope("all", 0)), (vec![2], vec![3]));
    // 对已删除的照片操作不出错, 也不会让它回来
    l.trash(&[1], false);
    l.call(json!({"op":"remove","ids":[1]}));
    assert_eq!((l.call(json!({"op":"detail","id":1})), l.scope("all", 0)), (Value::Null, vec![3]));
}

/// 重新导入仍在废纸篓里的照片: 不能只算「已跳过」, 要给出编号供恢复
#[test]
fn importing_trashed_photos_reports_them() {
    let l = Lib::pair();
    l.trash(&[1], true);
    let item = |p: &str| json!({"path":format!("/a/{p}"),"name":p,"raw":p.ends_with("CR3")});
    let again = |names: &[&str]| l.call(json!({"op":"import","items":names.iter().map(|n| item(n)).collect::<Vec<_>>()}));
    // 同一文件选了两次只报一次; 新照片照常入库
    let r = again(&["X.CR3", "X.JPG", "Y.JPG", "X.JPG", "N.JPG"]);
    assert_eq!((&r["added"], &r["skipped"], &r["trashed"]), (&json!(1), &json!(4), &json!([1, 2])));
    assert_eq!(l.scope("trash", 0), [1], "不自动恢复");
    // 只选了 RAW: 恢复时同名 JPEG 一起回来
    assert_eq!(again(&["X.CR3"])["trashed"], json!([1]));
    l.trash(&[1], false);
    assert_eq!((l.split("trash", 0), l.split("all", 0)), (vec![], vec![1, 2, 3, 4]));
    assert_eq!(again(&["X.CR3", "X.JPG"])["trashed"], json!([]));
}

/// 「全部已分析」之外还要说清有多少张读不到、多少张无法分析。成对的只算一张, 废纸篓里的不算
#[test]
fn counts_tell_unreachable_from_damaged() {
    let l = Lib::with(6);
    for i in [1, 2, 3] { l.call(json!({"op":"skip_analysis","id":i,"missing":true})); }
    l.call(json!({"op":"skip_analysis","id":4}));
    let n = || { let c = l.counts(); ["unreachable", "damaged", "pending"].map(|k| c[k].as_i64()) };
    assert_eq!(n(), [Some(3), Some(1), Some(2)]);
    l.trash(&[1, 4], true);
    assert_eq!(n(), [Some(2), Some(0), Some(2)]);
    l.call(json!({"op":"requeue","ids":[2]}));
    assert_eq!(n(), [Some(1), Some(0), Some(3)]);

    let p = Lib::pair();
    for i in [1, 2] { p.call(json!({"op":"skip_analysis","id":i,"missing":true})); }
    for pairs in [true, false] { assert_eq!(p.call(json!({"op":"counts","pairs":pairs}))["unreachable"], 1); }
}
