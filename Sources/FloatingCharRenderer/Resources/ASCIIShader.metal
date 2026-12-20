#include <metal_stdlib>
using namespace metal;

struct ASCIIUniforms {
    float2 viewportSize;
    float2 cellSize;
    float2 uvScale;
    float2 glyphCount;
    float4 tintColor;
    float4 backgroundColor;
    float brightness;
    float contrast;
    float gamma;
    uint colorMode;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut asciiVertex(uint vertexID [[vertex_id]]) {
    const float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    float2 pos = positions[vertexID];
    out.position = float4(pos, 0.0, 1.0);
    // Top-left UV origin to match CoreText glyph atlas and Metal textures.
    out.uv = float2(pos.x * 0.5 + 0.5, 1.0 - (pos.y * 0.5 + 0.5));
    return out;
}

fragment float4 asciiFragment(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> sourceTexture [[texture(0)]],
    texture2d<float, access::sample> glyphAtlas [[texture(1)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    sampler texSampler [[sampler(0)]]
) {
    float2 pixelPos = in.uv * uniforms.viewportSize;
    float2 cellSize = max(uniforms.cellSize, float2(1.0, 1.0));
    float2 cellCoord = floor(pixelPos / cellSize);
    float2 localUV = fract(pixelPos / cellSize);

    float2 cellCenterUV = ((cellCoord + 0.5) * cellSize) / max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 sourceUV = (cellCenterUV - 0.5) * uniforms.uvScale + 0.5;

    if (sourceUV.x < 0.0 || sourceUV.x > 1.0 || sourceUV.y < 0.0 || sourceUV.y > 1.0) {
        return float4(uniforms.backgroundColor.rgb, 1.0);
    }

    // 2x2 sub-cell average for stable luminance sampling.
    float2 halfCellUV = (0.25 * cellSize / max(uniforms.viewportSize, float2(1.0, 1.0))) * uniforms.uvScale;
    float3 c0 = sourceTexture.sample(texSampler, clamp(sourceUV + float2(-halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c1 = sourceTexture.sample(texSampler, clamp(sourceUV + float2( halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c2 = sourceTexture.sample(texSampler, clamp(sourceUV + float2(-halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c3 = sourceTexture.sample(texSampler, clamp(sourceUV + float2( halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 sampleRGB = 0.25 * (c0 + c1 + c2 + c3);

    // Rec. 709 relative luminance.
    float luma = dot(sampleRGB, float3(0.2126, 0.7152, 0.0722));
    luma = clamp((luma - 0.5) * uniforms.contrast + 0.5 + uniforms.brightness, 0.0, 1.0);
    if (uniforms.gamma > 0.0) {
        luma = pow(luma, 1.0 / uniforms.gamma);
    }
    luma = clamp(luma, 0.0, 1.0);

    // Mode 3 = inverted luminance.
    if (uniforms.colorMode == 3u) {
        luma = 1.0 - luma;
    }

    float rampCount = max(uniforms.glyphCount.x, 1.0);
    float maxIndex = max(rampCount - 1.0, 0.0);
    float glyphIndex = clamp(round(luma * maxIndex), 0.0, maxIndex);

    float2 atlasUV = float2((glyphIndex + localUV.x) / rampCount, localUV.y);
    float glyphAlpha = glyphAtlas.sample(texSampler, atlasUV).r;

    float3 foreground;
    switch (uniforms.colorMode) {
        case 0u: // monochrome
            foreground = float3(1.0);
            break;
        case 2u: // fullColor
            foreground = sampleRGB;
            break;
        default: // tinted (1) or inverted (3)
            foreground = uniforms.tintColor.rgb;
            break;
    }

    float3 finalRGB = mix(uniforms.backgroundColor.rgb, foreground, glyphAlpha);
    return float4(finalRGB, 1.0);
}
