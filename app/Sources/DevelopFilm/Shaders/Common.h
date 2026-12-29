#ifndef DF_COMMON_H
#define DF_COMMON_H
#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

constexpr sampler kLinear(coord::normalized, address::clamp_to_edge, filter::linear);

constant float kMidGray = 0.184f;

// 色彩矩阵由 Rec.2020 / Display P3 / sRGB 原色与 OkLab 定义推出, 列主序
constant float3x3 kRGBtoLMS = float3x3(float3(0.61668844f, 0.26514020f, 0.10015065f), float3(0.36015907f, 0.63585648f, 0.20400432f), float3(0.02304329f, 0.09903023f, 0.69632468f));
constant float3x3 kLMStoRGB = float3x3(float3(2.14014041f, -0.88483245f, -0.04857906f), float3(-1.24635595f, 2.16317272f, -0.45449091f), float3(0.10643173f, -0.27836159f, 1.50235629f));
constant float3x3 kLMStoLab = float3x3(float3(0.21045426f, 1.97799850f, 0.02590404f), float3(0.79361779f, -2.42859221f, 0.78277177f), float3(-0.00407205f, 0.45059371f, -0.80867577f));
constant float3x3 kLabToLMS = float3x3(float3(1.0f, 1.0f, 1.0f), float3(0.39633779f, -0.10556134f, -0.08948418f), float3(0.21580376f, -0.06385417f, -1.29148554f));
constant float3x3 k2020toP3 = float3x3(float3(1.34357825f, -0.06529745f, 0.00282179f), float3(-0.28217967f, 1.07578792f, -0.01959849f), float3(-0.06139858f, -0.01049046f, 1.01677671f));
constant float3x3 kP3to709 = float3x3(float3(1.22494018f, -0.04205695f, -0.01963755f), float3(-0.22494018f, 1.04205695f, -0.07863605f), float3(0.0f, 0.0f, 1.09827360f));
constant float3x3 k709toP3 = float3x3(float3(0.82246197f, 0.03319420f, 0.01708263f), float3(0.17753803f, 0.96680580f, 0.07239744f), float3(0.0f, 0.0f, 0.91051993f));
static inline float luma(float3 c) { return dot(c, float3(0.2627f, 0.6780f, 0.0593f)); }
static inline float toEV(float l) { return log2(max(l, 1e-5f) / kMidGray); }

static inline float3 toLab(float3 c) {
    float3 l = kRGBtoLMS * c;
    return kLMStoLab * (sign(l) * pow(abs(l), float3(1.0f / 3.0f)));
}
static inline float3 fromLab(float3 v) {
    float3 l = kLabToLMS * v;
    return kLMStoRGB * (l * l * l);
}

// 显示映射: 对数-逻辑曲线。18% 灰 → 0.2, 高光平滑滚降。
// 显示参照的 JPEG/HEIF 先过逆函数进入场景线性域, 与 RAW 共用全部调整, 未编辑时往返恒等。
constant float kToneP = 1.35f;
constant float kToneK = 0.4145f;
constant float kToneW = 1.015f;
static inline float3 toneMap(float3 x) {
    float3 p = pow(max(x, float3(0.0f)), float3(kToneP));
    return kToneW * p / (p + kToneK);
}
static inline float3 toneUnmap(float3 y) {
    float3 v = clamp(y / kToneW, float3(0.0f), float3(1.0f / kToneW));
    return pow(kToneK * v / (1.0f - v), float3(1.0f / kToneP));
}

static inline float3 encodeSRGB(float3 c) {
    c = max(c, float3(0.0f));
    return select(1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f, c * 12.92f, c <= 0.0031308f);
}
static inline float3 decodeSRGB(float3 c) {
    c = max(c, float3(0.0f));
    return select(pow((c + 0.055f) / 1.055f, float3(2.4f)), c / 12.92f, c <= 0.04045f);
}

/// 肤色门: OkLab 色相落在肤色区间且饱和度适中
static inline float skinTone(float3 rgb) {
    float3 v = toLab(max(rgb, float3(0.0f)));
    float c = length(v.yz) / max(v.x, 1e-3f);
    float h = atan2(v.z, v.y);
    return smoothstep(0.0f, 0.35f, h) * (1.0f - smoothstep(1.35f, 1.75f, h)) * smoothstep(0.02f, 0.06f, c) * (1.0f - smoothstep(0.32f, 0.45f, c));
}
/// mask: R 人物 G 主体 B 皮肤 A 天空; feat: R 脸 G 眼 B 嘴 A 眼下
static inline float skinWeight(float3 rgb, float4 mask, float4 feat) {
    float area = max(max(feat.x, mask.x * 0.8f), mask.z);
    return area * max(skinTone(rgb), mask.z * 0.7f) * (1.0f - saturate(feat.y + feat.z));
}
#endif
