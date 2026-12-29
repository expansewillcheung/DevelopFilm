// 场景线性域的全部调整: 白平衡、曝光、影调、局部、HSL、分级、人像。
#include "Common.h"

/// 对数亮度及其平方, 供自引导滤波。32 位浮点, 否则方差会被量化噪声淹没。
kernel void guidePrep(texture2d<float, access::sample> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float acc = 0.0f;
    for (uint i = 0; i < 16; ++i) {
        float2 o = (float2(i % 4, i / 4) + 0.5f) / 4.0f;
        acc += clamp(toEV(luma(src.sample(kLinear, (float2(gid) + o) / size).rgb)), -12.0f, 6.0f);
    }
    acc /= 16.0f;
    dst.write(float4(acc, acc * acc, 0.0f, 0.0f), gid);
}

kernel void guideCoefficients(texture2d<float, access::read> mean [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
    float2 v = mean.read(gid).xy;
    float a = max(v.y - v.x * v.x, 0.0f);
    a = a / (a + 0.35f); // ε = 0.35 EV²: 大于约 0.6 EV 的边缘视为结构, 不产生光晕
    dst.write(float4(a, v.x * (1.0f - a), 0.0f, 0.0f), gid);
}

/// 皮肤频段分解的输入, 以皮肤权重预乘: 模糊时头发和背景不会渗进皮肤。
kernel void skinPrep(texture2d<float, access::sample> src [[texture(0)]],
                     texture2d<float, access::sample> mask [[texture(1)]],
                     texture2d<float, access::sample> feat [[texture(2)]],
                     texture2d<float, access::write> dst [[texture(3)]],
                     uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float4 acc = float4(0.0f);
    for (uint i = 0; i < 4; ++i) {
        float2 uv = (float2(gid) + (float2(i % 2, i / 2) + 0.5f) / 2.0f) / size;
        float3 c = src.sample(kLinear, uv).rgb;
        float w = skinWeight(c, mask.sample(kLinear, uv), feat.sample(kLinear, uv));
        acc += float4(toEV(luma(c)), toLab(c).yz, 1.0f) * w;
    }
    dst.write(acc / 4.0f, gid);
}

/// 软阈值: 幅度小的起伏 (斑点、暗沉) 全部处理, 大的 (眉毛、鼻翼、轮廓) 逐渐放过。
static inline float blemish(float x, float limit) {
    float r = x / limit;
    return x / (1.0f + r * r * r * r);
}

static float skyGuess(float3 c, float2 uv, float ev) {
    float3 v = toLab(c);
    float h = atan2(v.z, v.y);
    float blue = (1.0f - smoothstep(-0.9f, -0.5f, h)) * smoothstep(0.02f, 0.06f, length(v.yz));
    float bright = smoothstep(1.0f, 2.5f, ev) * (1.0f - smoothstep(0.05f, 0.12f, length(v.yz)));
    return saturate(max(blue, bright)) * (1.0f - smoothstep(0.35f, 0.75f, uv.y));
}

static float localWeight(constant DFLocalUniforms &l, float2 uv, float aspect, float4 mask, float skin, float sky) {
    float w = 0.0f;
    float soft = max(l.feather, 2.0f) / 50.0f;
    switch (l.kind) {
        case 0: w = saturate((mask.y - 0.5f) / soft + 0.5f); break;
        case 1: w = 1.0f - saturate((mask.y - 0.5f) / soft + 0.5f); break;
        case 2: w = saturate((mask.x - 0.5f) / soft + 0.5f); break;
        case 3: w = skin; break;
        case 4: w = saturate((sky - 0.5f) / soft + 0.5f); break;
        case 5: {
            float2 k = float2(aspect, 1.0f);
            float2 d = (l.b - l.a) * k;
            float t = dot((uv - l.a) * k, d) / max(dot(d, d), 1e-8f);
            w = smoothstep(0.0f, 1.0f, (t - 0.5f) / soft + 0.5f);
            break;
        }
        default: {
            float d = length((uv - l.a) / max(abs(l.b), float2(1e-4f)));
            float f = clamp(l.feather / 100.0f, 0.01f, 1.0f);
            w = 1.0f - smoothstep(1.0f - f, 1.0f + f * 0.25f, d);
        }
    }
    return l.inverted != 0 ? 1.0f - w : w;
}

static inline float3 whiteBalance(float temp, float tint, constant DFDevelopUniforms &u) {
    float3 g = exp2(float3(temp * u.tempGain, -tint * u.tintGain, -temp * u.tempGain));
    return g / luma(g);
}

// 各色相在 OkLab 中的角度 (弧度): 红 橙 黄 绿 青 蓝 紫 洋红
constant float kHue[8] = {0.506f, 0.960f, 1.833f, 2.478f, 3.403f, 4.538f, 5.236f, 5.934f};

kernel void develop(texture2d<float, access::read> src [[texture(0)]],
                    texture2d<float, access::read> maskT [[texture(1)]],
                    texture2d<float, access::read> featT [[texture(2)]],
                    texture2d<float, access::sample> guide [[texture(3)]],
                    texture2d<float, access::sample> skinS [[texture(4)]],
                    texture2d<float, access::sample> skinL [[texture(5)]],
                    texture2d<float, access::write> dst [[texture(6)]],
                    constant DFDevelopUniforms &u [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5f) / size;
    float4 px = src.read(gid);
    float3 c = px.rgb;
    float4 mask = maskT.read(gid), feat = featT.read(gid);
    float skin = skinWeight(c, mask, feat);
    float ev = toEV(luma(c));

    // 自引导滤波底层: 大尺度明暗结构, 边缘不渗
    float2 ab = guide.sample(kLinear, uv).xy;
    float base = ab.x * clamp(ev, -12.0f, 6.0f) + ab.y;

    // ---- 人像: 中性灰 (加深减淡) 频段 ----
    float dEV = 0.0f;
    float2 dab = float2(0.0f);
    if (u.hasSkin != 0) {
        float4 s = skinS.sample(kLinear, uv), l = skinL.sample(kLinear, uv);
        float ok = smoothstep(0.02f, 0.15f, s.w) * smoothstep(0.02f, 0.15f, l.w);
        float3 sv = s.xyz / max(s.w, 1e-3f), lv = l.xyz / max(l.w, 1e-3f);
        float w = skin * ok;
        // 只压平中频明暗块面, 毛孔等高频 (ev - sv.x) 按「纹理保留」单独处理
        float mid = blemish(sv.x - lv.x, 0.30f);
        dEV -= w * u.smooth * mid;
        dEV -= w * u.smooth * (1.0f - u.pores) * 0.8f * blemish(ev - sv.x, 0.25f);
        dab -= w * u.even * 0.8f * (sv.yz - lv.yz);
        dab -= w * u.even * 0.4f * (toLab(c).yz - sv.yz);
        dEV += feat.w * ok * u.darkCircles * clamp(lv.x - sv.x + 0.12f, 0.0f, 0.8f);
        dab -= feat.w * ok * u.darkCircles * 0.6f * (sv.yz - lv.yz);
    } else {
        dEV += feat.w * u.darkCircles * 0.25f * skinTone(c);
    }
    dEV += skin * u.whiten * 0.45f;
    if (feat.y > 0.0f) {
        // 亮眼: 提亮眼白与虹膜反光, 保留瞳孔和睫毛的深色
        float open = smoothstep(-4.0f, -1.0f, ev);
        dEV += feat.y * u.eyeBright * (0.55f * open + 0.5f * clamp(ev - base, -0.6f, 0.6f));
    }

    // ---- 局部调整累加 ----
    float exposure = u.exposure, contrast = u.contrast, highlights = u.highlights, shadows = u.shadows;
    float temp = u.temp, tint = u.tint, saturation = u.saturation, clarity = u.clarity;
    if (u.localCount > 0) {
        float2 s = float2x2(u.m.xy, u.m.zw) * uv + u.t;
        float sky = max(mask.w, skyGuess(c, s, ev) * (1.0f - mask.x));
        for (uint i = 0; i < u.localCount; ++i) {
            constant DFLocalUniforms &l = u.locals[i];
            float w = localWeight(l, s, u.aspect, mask, skin, sky);
            exposure += w * l.exposure;
            contrast += w * l.contrast;
            highlights += w * l.highlights;
            shadows += w * l.shadows;
            temp += w * l.temp;
            tint += w * l.tint;
            saturation += w * l.saturation;
            clarity += w * l.clarity;
        }
    }

    c *= whiteBalance(temp, tint, u) * exp2(exposure + dEV);
    float L = toEV(luma(c));
    float B = base + exposure;

    // ---- 去朦胧: 按局部均值估计空气光 ----
    if (u.dehaze > 0.0f) {
        float lm = kMidGray * exp2(B);
        float veil = u.dehaze * 0.30f * min(lm, 1.2f);
        c = max(c - veil, c * 0.08f) * pow(lm / max(lm - veil, 1e-4f), 0.65f);
        L = toEV(luma(c));
    } else if (u.dehaze < 0.0f) {
        c = mix(c, float3(0.42f), -u.dehaze * 0.3f);
        L = toEV(luma(c));
    }

    // ---- 影调: 用底层决定区域, 细节原样跟随 ----
    float t = 0.0f;
    t += shadows * 1.7f * (1.0f - smoothstep(-5.0f, 0.3f, B)) * smoothstep(-12.0f, -6.0f, B);
    t += highlights * 1.8f * smoothstep(-0.2f, 4.0f, B);
    t += u.whites * 1.1f * smoothstep(0.5f, 3.5f, L);
    t += u.blacks * 1.6f * (1.0f - smoothstep(-6.0f, -1.5f, L));
    t += contrast * 0.6f * 4.0f * tanh(B * 0.25f);
    float detail = clamp(ev - base, -2.0f, 2.0f);
    float midtones = 1.0f - smoothstep(2.0f, 5.0f, abs(B));
    t += clarity * 0.8f * detail * midtones;
    if (u.texture != 0.0f) {
        // 纹理: 几像素尺度的细节; 大跳变 (边缘) 自动减权
        int r = max(int(u.detailRadius + 0.5f), 1);
        int2 lim = int2(size) - 1, g = int2(gid);
        float n = 0.0f;
        int2 o[8] = {int2(r, 0), int2(-r, 0), int2(0, r), int2(0, -r), int2(r, r), int2(-r, r), int2(r, -r), int2(-r, -r)};
        for (int i = 0; i < 8; ++i) { n += toEV(luma(src.read(uint2(clamp(g + o[i], int2(0), lim))).rgb)); }
        float hf = ev - n * 0.125f;
        t += u.texture * 1.1f * hf / (1.0f + 3.0f * abs(hf)) * midtones;
    }
    c *= exp2(clamp(t, -8.0f, 8.0f));

    // ---- 色彩 (OkLab) ----
    float3 v = toLab(max(c, float3(0.0f)));
    v.yz += dab * max(v.x, 0.0f) / max(toLab(px.rgb).x, 1e-2f);
    float C = length(v.yz);
    float h = atan2(v.z, v.y);
    if (h < 0.0f) { h += 2.0f * M_PI_F; }
    float rel = C / max(v.x, 1e-3f); // 与亮度无关的彩度
    float dH = 0.0f, dS = 0.0f, dL = 0.0f;
    for (uint i = 0; i < 8; ++i) {
        float lo = kHue[(i + 7) % 8], mid = kHue[i], hi = kHue[(i + 1) % 8];
        float a = fmod(mid - lo + 2.0f * M_PI_F, 2.0f * M_PI_F), b = fmod(hi - mid + 2.0f * M_PI_F, 2.0f * M_PI_F);
        float d = h - mid;
        d -= 2.0f * M_PI_F * round(d / (2.0f * M_PI_F));
        float w = d < 0.0f ? saturate(1.0f + d / a) : saturate(1.0f - d / b);
        w = w * w * (3.0f - 2.0f * w);
        dH += w * u.hsl[i].x;
        dS += w * u.hsl[i].y;
        dL += w * u.hsl[i].z;
    }
    float chromatic = smoothstep(0.01f, 0.08f, rel);
    float lightEV = dL * chromatic;
    if (u.monochrome != 0) {
        v.yz = float2(0.0f);
        lightEV *= 1.6f;
    } else {
        h += dH * chromatic;
        // 自然饱和度: 低彩度提得多, 肤色少动
        float vib = u.vibrance * (1.0f - smoothstep(0.05f, 0.30f, rel)) * (1.0f - 0.6f * skinTone(c));
        C *= max(0.0f, 1.0f + dS) * max(0.0f, 1.0f + saturation) * max(0.0f, 1.0f + vib);
        // 美白时略减肤色黄度; 白牙减黄提亮; 唇色只作用于偏红区域
        v.yz = float2(cos(h), sin(h)) * C;
        v.z *= 1.0f - 0.25f * skin * u.whiten;
        float white = feat.z * (1.0f - smoothstep(0.06f, 0.12f, rel)) * smoothstep(-2.5f, -0.5f, L);
        v.z *= 1.0f - 0.8f * white * u.teeth;
        lightEV += white * u.teeth * 0.45f;
        // 唇色比周围皮肤更偏红 (色相角更小), 据此与皮肤、牙齿区分
        float hr = h > M_PI_F ? h - 2.0f * M_PI_F : h;
        float lip = feat.z * smoothstep(0.07f, 0.13f, rel) * smoothstep(-0.6f, -0.2f, hr) * (1.0f - smoothstep(0.55f, 0.85f, hr));
        v.y += lip * u.lips * 0.03f * v.x;
        v.yz *= 1.0f + lip * u.lips * 0.5f;
    }
    v *= exp2(lightEV / 3.0f); // OkLab 是立方根域

    float now = toEV(luma(max(fromLab(v), float3(0.0f))));
    float sh = 1.0f - smoothstep(-3.5f, 0.0f, now), hi = smoothstep(0.0f, 3.0f, now), md = saturate(1.0f - sh - hi);
    v.yz += (u.gradeShadows.xy * sh + u.gradeMidtones.xy * md + u.gradeHighlights.xy * hi) * max(v.x, 0.12f);
    v *= exp2((u.gradeShadows.z * sh + u.gradeMidtones.z * md + u.gradeHighlights.z * hi) / 3.0f);

    dst.write(float4(clamp(fromLab(v), float3(0.0f), float3(1000.0f)), px.a), gid);
}

/// 柔光镜: 两级散射按能量守恒混合。
kernel void glowMix(texture2d<float, access::read> src [[texture(0)]],
                    texture2d<float, access::sample> inner [[texture(1)]],
                    texture2d<float, access::sample> outer [[texture(2)]],
                    texture2d<float, access::write> dst [[texture(3)]],
                    constant float &amount [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float4 c = src.read(gid);
    float3 g = inner.sample(kLinear, uv).rgb * 0.6f + outer.sample(kLinear, uv).rgb * 0.4f;
    dst.write(float4(mix(c.rgb, g, amount * 0.45f), c.a), gid);
}
