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

struct FragmentUniforms {
    float sharpness;
    float isFullRange;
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

// BT.709 Full-Range / Video-Range NV12 (Y + CbCr) to sRGB conversion
// with lightweight luma-only Contrast-Adaptive Sharpening (CAS) for razor-sharp text.
fragment float4 videoFragmentNV12(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> textureY [[texture(0)]],
    texture2d<float, access::sample> textureCbCr [[texture(1)]],
    constant FragmentUniforms &frag [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    float y = textureY.sample(s, in.texCoord).r;

    if (frag.sharpness > 0.001) {
        float2 texel = float2(1.0 / float(textureY.get_width()), 1.0 / float(textureY.get_height()));
        float yN = textureY.sample(s, in.texCoord + float2(0.0, -texel.y)).r;
        float yS = textureY.sample(s, in.texCoord + float2(0.0,  texel.y)).r;
        float yW = textureY.sample(s, in.texCoord + float2(-texel.x, 0.0)).r;
        float yE = textureY.sample(s, in.texCoord + float2( texel.x, 0.0)).r;

        float mn = min(y, min(min(yN, yS), min(yW, yE)));
        float mx = max(y, max(max(yN, yS), max(yW, yE)));
        float amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
        float weight = -amp * mix(0.0, 0.20, saturate(frag.sharpness));
        y = saturate((y + weight * (yN + yS + yW + yE)) / (1.0 + 4.0 * weight));
    }

    float2 cbcr = textureCbCr.sample(s, in.texCoord).rg;

    float yAdj;
    float cbAdj;
    float crAdj;
    if (frag.isFullRange > 0.5) {
        yAdj  = y;
        cbAdj = cbcr.x - 0.5;
        crAdj = cbcr.y - 0.5;
    } else {
        yAdj  = (y - 16.0 / 255.0) * (255.0 / 219.0);
        cbAdj = (cbcr.x - 0.5) * (255.0 / 224.0);
        crAdj = (cbcr.y - 0.5) * (255.0 / 224.0);
    }

    float r = yAdj + 1.5748   * crAdj;
    float g = yAdj - 0.187324 * cbAdj - 0.468124 * crAdj;
    float b = yAdj + 1.8556   * cbAdj;

    return float4(saturate(float3(r, g, b)), 1.0);
}
