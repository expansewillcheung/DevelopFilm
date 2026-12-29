// Swift 与 Metal 共用的常量块布局。只用 simd 标量/向量, 两边对齐规则一致。
#ifndef SHADER_TYPES_H
#define SHADER_TYPES_H
#include <simd/simd.h>

#ifdef __METAL_VERSION__
typedef uint DFUInt;
#else
#include <stdint.h>
typedef uint32_t DFUInt;
#endif

#define DF_MAX_FACES 8
#define DF_MAX_LOCALS 16

typedef struct {
    vector_float4 m;       // 输出 UV → 原图 UV: x' = m.x*x + m.z*y + t.x, y' = m.y*x + m.w*y + t.y
    vector_float2 t;
    vector_float2 pad;
    float aspect;        // 原图宽高比; 下列形变都在 (x*aspect, y) 空间
    float slim, jaw, chin, eyes, nose; // 0...1, chin -1...1
    DFUInt faceCount, spotCount, isRaw, hasLiquify, hasMasks, taps;
} DFWarpUniforms;

typedef struct {
    vector_float2 center, axis; // axis: 脸部向右的单位向量
    vector_float2 size, eyeL, eyeR, nose, mouth, chin, mouthSize;
    float eyeRadius, pad;
    vector_float2 jaw[8];       // 从左到右等距重采样的轮廓
} DFFaceUniforms;

typedef struct {
    vector_float2 center, source; // 原图 UV
    float radius;               // (x*aspect, y) 空间
    float pad;
} DFSpotUniforms;

typedef struct {
    vector_float2 center, delta; // 原图 UV
    float radius, strength;    // 半径在 (x*aspect, y) 空间
    float aspect;
    DFUInt tool;
} DFStampUniforms;

typedef struct {
    vector_float2 a, b;
    float feather, exposure, contrast, highlights;
    float shadows, temp, tint, saturation;
    float clarity;
    DFUInt kind, inverted, pad;
} DFLocalUniforms;

typedef struct {
    vector_float4 m;
    vector_float2 t;
    float aspect, pad0;
    float exposure, contrast, highlights, shadows;
    float whites, blacks, temp, tint;
    float vibrance, saturation, texture, clarity;
    float dehaze, detailRadius, smooth, pores;
    float even, whiten, eyeBright, teeth;
    float darkCircles, lips, tempGain, tintGain;
    DFUInt monochrome, localCount, hasSkin, pad;
    vector_float4 gradeShadows, gradeMidtones, gradeHighlights; // xy = OkLab 偏移, z = 亮度 EV
    vector_float4 hsl[8];                                       // x 色相(弧度) y 饱和 z 明度
    DFLocalUniforms locals[DF_MAX_LOCALS];
} DFDevelopUniforms;

typedef struct {
    matrix_float3x3 rgbToXYZ, xyzToRGB, couplers;
    vector_float3 densityMax, paperMax, halation, scatter;
    vector_float2 logE, paperLogE;
    float exposure;    // 2^胶片EV
    float printOffset; // log10
    float grain;       // 1 µm 标准差 → 当前像素的系数
    float tailWeight;
    float amount;      // 0 = 原片, 1 = 完全胶片
    DFUInt positive, hasPaper, noiseX, noiseY;
} DFFilmUniforms;

typedef struct {
    vector_float2 viewOrigin, viewSize; // 当前视口在画面中的归一化位置
    float aspect, sharpen, vignette, lutAmount;
    float lutSize;
    DFUInt film, hasCurve, pad;
    vector_float4 lutMin, lutScale; // LUT 坐标 = (输入 - lutMin) × lutScale
} DFFinishUniforms;

typedef struct { vector_float4 region; } DFRegion; // 像素 x0 y0 x1 y1
#endif
