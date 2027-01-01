// DevelopFilm Rust 核心的 C 接口。与 core/src/ffi.rs 保持一致。
// 返回 char* 的函数都要用 df_string_free 释放; JSON 均为 UTF-8。
#ifndef DFCORE_H
#define DFCORE_H
#include <stdbool.h>
#include <stdint.h>

typedef struct DFCatalog DFCatalog;
typedef struct DFFilm DFFilm;

typedef struct {
    int64_t id;
    double taken;
    int64_t group;
    uint32_t width, height, issues;
    float score;
    uint8_t rating;
    int8_t flag, suggestion;
    uint8_t bits; // 1 raw, 2 已编辑, 4 收藏, 8 已分析, 16 有同名 JPEG
    uint32_t version;
} DFCell;

// 胶片显影后怎么看: 0 印相 (反转片直接观看), 1 扫描仪扫底片, 2 观片台 (灯箱上直接看底片)
enum { DF_OUTPUT_PRINT = 0, DF_OUTPUT_SCAN = 1, DF_OUTPUT_LIGHTBOX = 2 };
// push: 推冲 (+) / 减冲 (-) 档数, -1...2。scanner: df_film_scanners 列表中的序号, 只在扫描时有用
typedef struct { float m_shift, y_shift, paper_gamma, couplers, push; uint32_t output, scanner; } DFFilmParams;

typedef struct {
    const float *exposure_map, *film_curve, *film_curve0, *grain, *lut1, *paper_curve, *lut2;
    float rgb_to_xyz[9], xyz_to_rgb[9], couplers[9];
    float log_e[2], paper_log_e[2];
    float density_max[3], paper_max[3], halation[3];
    float halation_sigma_um;
    float scan_sigma_um[2]; // 扫描仪光学模糊的 σ (底片上的 µm): 135, 120; 不扫描时为 0
    uint32_t positive, has_paper;
} DFFilmView;

void df_string_free(char *_Nullable s);

DFCatalog *_Nullable df_catalog_open(const char *_Nonnull path, char *_Nullable *_Nullable error);
char *_Nullable df_catalog_salvage(const char *_Nonnull from, const char *_Nonnull to);
void df_catalog_close(DFCatalog *_Nullable c);
char *_Nullable df_catalog_call(const DFCatalog *_Nonnull c, const char *_Nonnull request);
DFCell *_Nullable df_catalog_query(const DFCatalog *_Nonnull c, const char *_Nonnull filter, int64_t *_Nonnull count);
void df_cells_free(DFCell *_Nullable cells, int64_t count);

char *_Nullable df_film_profiles(void);
// JSON 数组 [{"id","name","note"}], 序号即 DFFilmParams.scanner
char *_Nullable df_film_scanners(void);
DFFilm *_Nullable df_film_build(const char *_Nonnull film, const char *_Nullable paper, DFFilmParams params);
DFFilmView df_film_view(const DFFilm *_Nonnull film);
float df_film_print_offset(const DFFilm *_Nonnull film, float film_ev);
void df_film_eval(const DFFilm *_Nonnull film, float *_Nonnull rgb, float film_ev, float print_ev);
void df_film_free(DFFilm *_Nullable film);

char *_Nullable df_analyze(const float *_Nonnull rgba, uint32_t w, uint32_t h, const char *_Nonnull context);
char *_Nullable df_match(const float *_Nonnull rgba, uint32_t w, uint32_t h, const float *_Nonnull ref, uint32_t rw, uint32_t rh);
void df_curve(const float *_Nullable points, uint32_t count, float *_Nonnull out, uint32_t n);
float *_Nullable df_cube_parse(const char *_Nonnull text, uint32_t *_Nonnull size, float *_Nonnull domain, char *_Nullable *_Nullable error);
void df_floats_free(float *_Nullable p, uint64_t count);

bool df_cache_prepare(const char *_Nonnull dir);
uint64_t df_cache_usage(const char *_Nonnull dir);
int64_t df_cache_trim(const char *_Nonnull dir, uint64_t budget);
#endif
