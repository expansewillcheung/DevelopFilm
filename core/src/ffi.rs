//! C ABI。所有入口都捕获 panic: 核心出错时返回空值, 不会带崩界面进程。
use crate::{auto, cache, catalog::{self, Catalog, Cell, Filter}, data::FilmData, film::{FilmParams, FilmTables}, lut};
use serde_json::{Value, json};
use std::{ffi::{CStr, CString, OsStr, c_char}, os::unix::ffi::OsStrExt, panic::{AssertUnwindSafe, catch_unwind}, path::Path, ptr};

fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(fallback)
}
/// # Safety: p 为空或指向以 0 结尾的 UTF-8
unsafe fn text<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { unsafe { CStr::from_ptr(p) }.to_str().ok() }
}
unsafe fn path<'a>(p: *const c_char) -> Option<&'a Path> {
    if p.is_null() { None } else { Some(Path::new(OsStr::from_bytes(unsafe { CStr::from_ptr(p) }.to_bytes()))) }
}
fn out(v: Value) -> *mut c_char {
    CString::new(v.to_string()).map_or(ptr::null_mut(), CString::into_raw)
}
fn reply(r: Result<Value, String>) -> *mut c_char {
    out(match r { Ok(v) => json!({"ok": v}), Err(e) => json!({"error": e}) })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_string_free(p: *mut c_char) {
    if !p.is_null() { drop(unsafe { CString::from_raw(p) }) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_catalog_open(p: *const c_char, error: *mut *mut c_char) -> *mut Catalog {
    guard(ptr::null_mut(), || {
        let r = unsafe { path(p) }.ok_or("路径无效".to_string()).and_then(|p| Catalog::open(p).map_err(|e| catalog::explain(&e)));
        match r {
            Ok(c) => Box::into_raw(Box::new(c)),
            Err(e) => {
                if !error.is_null() { unsafe { *error = CString::new(e).unwrap_or_default().into_raw() } }
                ptr::null_mut()
            }
        }
    })
}
/// 从损坏的图库抢救出还能读的记录, 写到新文件 to
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_catalog_salvage(from: *const c_char, to: *const c_char) -> *mut c_char {
    guard(ptr::null_mut(), || unsafe { reply(path(from).zip(path(to)).ok_or("路径无效".to_string()).and_then(|(a, b)| catalog::salvage(a, b).map_err(|e| catalog::explain(&e)))) })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_catalog_close(c: *mut Catalog) {
    if !c.is_null() { drop(unsafe { Box::from_raw(c) }) }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_catalog_call(c: *const Catalog, req: *const c_char) -> *mut c_char {
    guard(ptr::null_mut(), || unsafe { reply(c.as_ref().zip(text(req)).ok_or("空请求".into()).and_then(|(c, r)| c.call(r))) })
}
/// 返回的数组用 df_cells_free 释放。出错返回 NULL 且 *count = -1。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_catalog_query(c: *const Catalog, filter: *const c_char, count: *mut i64) -> *mut Cell {
    unsafe { *count = -1 };
    guard(ptr::null_mut(), || {
        let Some((c, f)) = (unsafe { c.as_ref().zip(text(filter)) }) else { return ptr::null_mut() };
        let Some(v) = serde_json::from_str::<Filter>(f).ok().and_then(|f| c.query(&f).ok()) else { return ptr::null_mut() };
        unsafe { *count = v.len() as i64 };
        Box::into_raw(v.into_boxed_slice()) as *mut Cell
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_cells_free(p: *mut Cell, count: i64) {
    if !p.is_null() { drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(p, count.max(0) as usize)) }) }
}

/// 与 include/dfcore.h 的 DFFilmView 一致; 指针随句柄存活。
#[repr(C)]
pub struct FilmView {
    pub exposure_map: *const f32,
    pub film_curve: *const f32,
    pub film_curve0: *const f32,
    pub grain: *const f32,
    pub lut1: *const f32,
    pub paper_curve: *const f32,
    pub lut2: *const f32,
    pub rgb_to_xyz: [f32; 9],
    pub xyz_to_rgb: [f32; 9],
    pub couplers: [f32; 9],
    pub log_e: [f32; 2],
    pub paper_log_e: [f32; 2],
    pub density_max: [f32; 3],
    pub paper_max: [f32; 3],
    pub halation: [f32; 3],
    pub halation_sigma_um: f32,
    pub scan_sigma_um: [f32; 2],
    pub positive: u32,
    pub has_paper: u32,
}
#[unsafe(no_mangle)]
pub extern "C" fn df_film_profiles() -> *mut c_char {
    guard(ptr::null_mut(), || out(crate::process::catalog(FilmData::get().profiles())))
}
#[unsafe(no_mangle)]
pub extern "C" fn df_film_scanners() -> *mut c_char {
    guard(ptr::null_mut(), || out(json!(crate::scan::SCANNERS)))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_film_build(film: *const c_char, paper: *const c_char, p: FilmParams) -> *mut FilmTables {
    guard(ptr::null_mut(), || unsafe { text(film).and_then(|f| FilmTables::build(f, text(paper), p)) }.map_or(ptr::null_mut(), |t| Box::into_raw(Box::new(t))))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_film_view(t: *const FilmTables) -> FilmView {
    let t = unsafe { &*t };
    FilmView {
        exposure_map: t.exposure_map.as_ptr(), film_curve: t.film_curve.as_ptr(), film_curve0: t.film_curve0.as_ptr(), grain: t.grain.as_ptr(),
        lut1: t.lut1.as_ptr(), paper_curve: t.paper_curve.as_ptr(), lut2: t.lut2.as_ptr(),
        rgb_to_xyz: t.rgb_to_xyz, xyz_to_rgb: t.xyz_to_rgb, couplers: t.couplers, log_e: t.log_e, paper_log_e: t.paper_log_e,
        density_max: t.density_max, paper_max: t.paper_max, halation: t.halation, halation_sigma_um: t.halation_sigma_um, scan_sigma_um: t.scan_sigma_um,
        positive: t.positive as u32, has_paper: t.has_paper as u32,
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_film_print_offset(t: *const FilmTables, film_ev: f32) -> f32 {
    guard(0.0, || unsafe { t.as_ref() }.map_or(0.0, |t| t.print_offset(film_ev)))
}
/// CPU 参考实现, 供自检与 GPU 结果对照。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_film_eval(t: *const FilmTables, rgb: *mut f32, film_ev: f32, print_ev: f32) {
    guard((), || unsafe {
        let s = std::slice::from_raw_parts_mut(rgb, 3);
        let o = (*t).eval([s[0] as f64, s[1] as f64, s[2] as f64], film_ev, print_ev);
        for c in 0..3 { s[c] = o[c] as f32 }
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_film_free(t: *mut FilmTables) {
    if !t.is_null() { drop(unsafe { Box::from_raw(t) }) }
}

unsafe fn image<'a>(px: *const f32, w: u32, h: u32) -> Option<auto::Image<'a>> {
    let (w, h) = (w as usize, h as usize);
    if px.is_null() || w * h == 0 { return None }
    Some(auto::Image { px: unsafe { std::slice::from_raw_parts(px, w * h * 4) }, w, h })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_analyze(px: *const f32, w: u32, h: u32, context: *const c_char) -> *mut c_char {
    guard(ptr::null_mut(), || {
        let c = unsafe { text(context) }.and_then(|t| serde_json::from_str(t).ok()).unwrap_or_default();
        unsafe { image(px, w, h) }.and_then(|i| auto::analyze(&i, &c)).map_or(ptr::null_mut(), |r| out(json!(r)))
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_match(px: *const f32, w: u32, h: u32, reference: *const f32, rw: u32, rh: u32) -> *mut c_char {
    guard(ptr::null_mut(), || unsafe { image(px, w, h).zip(image(reference, rw, rh)) }.and_then(|(a, b)| auto::match_look(&a, &b)).map_or(ptr::null_mut(), |r| out(json!(r))))
}

/// points = [x0,y0,x1,y1,...]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_curve(points: *const f32, count: u32, dst: *mut f32, n: u32) {
    guard((), || {
        let p: Vec<(f32, f32)> = if count == 0 { vec![] } else { unsafe { std::slice::from_raw_parts(points, count as usize * 2) }.chunks_exact(2).map(|c| (c[0], c[1])).collect() };
        lut::curve(&p, unsafe { std::slice::from_raw_parts_mut(dst, n as usize) })
    })
}
/// domain 写入 6 个数: 首格与末格对应的输入值 (各 RGB)。
/// 返回 size³×4 的 f32, 用 df_floats_free 释放; 失败返回 NULL 并写 error。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_cube_parse(src: *const c_char, size: *mut u32, domain: *mut f32, error: *mut *mut c_char) -> *mut f32 {
    guard(ptr::null_mut(), || match unsafe { text(src) }.ok_or("不是 UTF-8 文本".to_string()).and_then(lut::parse_cube) {
        Ok(c) => {
            unsafe {
                *size = c.size as u32;
                ptr::copy_nonoverlapping([c.lo, c.hi].as_ptr() as *const f32, domain, 6);
            }
            Box::into_raw(c.values.into_boxed_slice()) as *mut f32
        }
        Err(e) => {
            if !error.is_null() { unsafe { *error = CString::new(e).unwrap_or_default().into_raw() } }
            ptr::null_mut()
        }
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_floats_free(p: *mut f32, count: u64) {
    if !p.is_null() { drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(p, count as usize)) }) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_cache_prepare(dir: *const c_char) -> bool {
    guard(false, || unsafe { path(dir) }.is_some_and(|d| cache::prepare(d).is_ok()))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_cache_usage(dir: *const c_char) -> u64 {
    guard(0, || unsafe { path(dir) }.map_or(0, cache::usage))
}
/// 返回释放的字节数, 失败为 -1
#[unsafe(no_mangle)]
pub unsafe extern "C" fn df_cache_trim(dir: *const c_char, budget: u64) -> i64 {
    guard(-1, || unsafe { path(dir) }.and_then(|d| cache::trim(d, budget).ok()).map_or(-1, |v| v as i64))
}
