#include <metal_stdlib>
using namespace metal;

struct ARBackgroundOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex ARBackgroundOut arBackgroundVertex(uint vertexID [[vertex_id]],
                                          constant float3x3 &viewToImage [[buffer(0)]]) {
    float2 corner = float2((vertexID & 1) != 0 ? 1.0 : -1.0, (vertexID & 2) != 0 ? 1.0 : -1.0);
    float2 view = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    ARBackgroundOut out;
    out.position = float4(corner, 0.0, 1.0);
    out.texCoord = (viewToImage * float3(view, 1.0)).xy;
    return out;
}

fragment float4 arBackgroundFragment(ARBackgroundOut in [[stage_in]],
                                     texture2d<float> luma [[texture(0)]],
                                     texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler linearSampler(address::clamp_to_edge, filter::linear);
    const float4x4 ycbcrToRGB = float4x4(float4(1.0, 1.0, 1.0, 0.0),
                                         float4(0.0, -0.3441, 1.772, 0.0),
                                         float4(1.402, -0.7141, 0.0, 0.0),
                                         float4(-0.701, 0.5291, -0.886, 1.0));
    float4 ycbcr = float4(luma.sample(linearSampler, in.texCoord).r,
                          chroma.sample(linearSampler, in.texCoord).rg, 1.0);
    return float4((ycbcrToRGB * ycbcr).rgb, 1.0);
}
