#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct ViewportUniforms {
    float2 scale;
    float2 offset;
};

vertex VertexOut videoVertexShader(
    uint vertexID [[vertex_id]],
    constant ViewportUniforms &uniforms [[buffer(0)]]
) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    float2 pos = positions[vertexID] * uniforms.scale + uniforms.offset;
    out.position = float4(pos, 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

// BT.709 video-range NV12 (Y + CbCr) to sRGB conversion
fragment float4 videoFragmentNV12(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> textureY [[texture(0)]],
    texture2d<float, access::sample> textureCbCr [[texture(1)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    float y  = textureY.sample(s, in.texCoord).r;
    float2 cbcr = textureCbCr.sample(s, in.texCoord).rg;

    float yAdj  = (y - 16.0 / 255.0) * (255.0 / 219.0);
    float cbAdj = cbcr.x - 0.5;
    float crAdj = cbcr.y - 0.5;

    float r = yAdj + 1.5748 * crAdj;
    float g = yAdj - 0.1873 * cbAdj - 0.4681 * crAdj;
    float b = yAdj + 1.8556 * cbAdj;

    return float4(saturate(float3(r, g, b)), 1.0);
}
