#include <metal_stdlib>
using namespace metal;

// 把渲染结果贴到画布。position 为 drawable 的 NDC, 纹理首行在上。
struct PresentVertex { float4 position [[position]]; float2 uv; };

vertex PresentVertex presentVertex(uint i [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    float2 uv = float2(i & 1, i >> 1);
    return { float4(rect.xy + uv * rect.zw, 0.0f, 1.0f), uv };
}

fragment half4 presentFragment(PresentVertex in [[stage_in]], texture2d<half> image [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return half4(image.sample(s, in.uv).rgb, 1.0h);
}
