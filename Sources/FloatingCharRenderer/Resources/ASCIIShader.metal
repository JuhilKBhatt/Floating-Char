#include <metal_stdlib>
using namespace metal;

struct ASCIIUniforms {
    float2 viewportSize;
    float2 cellSize;
    float2 uvScale;
    float2 glyphInfo;       // x = glyphCount, y = sharpness
    float4 tintColor;
    float4 backgroundColor;
    float4 viewportRegion;  // x = offsetU, y = offsetV, z = scaleU, w = scaleV
    float brightness;
    float contrast;
    float gamma;
    float saturation;
    float backgroundBleed;
    uint colorMode;         // 0=mono, 1=tinted, 2=fullColor, 3=inverted, 4=palette
    uint paletteID;         // 0..6
    uint perPixelColor;     // 0 or 1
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
    // Top-left UV origin matching CoreText glyph slices and Metal textures.
    out.uv = float2(pos.x * 0.5 + 0.5, 1.0 - (pos.y * 0.5 + 0.5));
    return out;
}

static inline float3 ramp4(float3 c0, float3 c1, float3 c2, float3 c3, float t) {
    float s = clamp(t, 0.0, 1.0) * 3.0;
    if (s < 1.0) { return mix(c0, c1, s); }
    if (s < 2.0) { return mix(c1, c2, s - 1.0); }
    return mix(c2, c3, s - 2.0);
}

static inline float3 samplePalette(uint paletteID, float t) {
    switch (paletteID) {
        case 0u: // cyberpunk
            return ramp4(float3(0.08, 0.04, 0.24),
                         float3(0.75, 0.12, 0.65),
                         float3(0.05, 0.85, 0.98),
                         float3(1.00, 0.96, 0.82), t);
        case 1u: // sunset
            return ramp4(float3(0.14, 0.04, 0.20),
                         float3(0.76, 0.16, 0.34),
                         float3(1.00, 0.52, 0.18),
                         float3(1.00, 0.92, 0.58), t);
        case 2u: // ocean
            return ramp4(float3(0.02, 0.06, 0.18),
                         float3(0.04, 0.34, 0.58),
                         float3(0.12, 0.78, 0.82),
                         float3(0.86, 0.98, 1.00), t);
        case 3u: // synthwave
            return ramp4(float3(0.07, 0.02, 0.18),
                         float3(0.38, 0.10, 0.72),
                         float3(1.00, 0.18, 0.62),
                         float3(0.28, 0.96, 0.98), t);
        case 4u: // thermal
            return ramp4(float3(0.06, 0.02, 0.28),
                         float3(0.68, 0.08, 0.42),
                         float3(0.98, 0.46, 0.08),
                         float3(1.00, 0.98, 0.68), t);
        case 5u: // matrix
            return ramp4(float3(0.01, 0.06, 0.02),
                         float3(0.04, 0.38, 0.14),
                         float3(0.18, 0.88, 0.36),
                         float3(0.82, 1.00, 0.86), t);
        default: // amber (6)
            return ramp4(float3(0.08, 0.03, 0.00),
                         float3(0.56, 0.24, 0.02),
                         float3(0.98, 0.64, 0.12),
                         float3(1.00, 0.95, 0.76), t);
    }
}

static inline float luma709(float3 rgb) {
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

static inline float3 applyStrokeLift(float3 vibrantColor) {
    float maxCh = max(max(vibrantColor.r, vibrantColor.g), vibrantColor.b);
    if (maxCh <= 0.002) {
        return vibrantColor;
    }
    float lifted = min(1.55, maxCh * 1.90 + 0.36);
    return (vibrantColor / maxCh) * mix(maxCh, lifted, 0.90);
}

// Pass 1: Runs once per ASCII cell (~350x fewer invocations than fragment shading).
// Computes 2x2 average, 4-neighbor sharpness, perceptual luminance curve, glyph index,
// foreground color, and ambient underlay into compact GPU-private grid textures.
kernel void asciiCellCompute(
    texture2d<float, access::sample> sourceTexture [[texture(0)]],
    texture2d<float, access::write> cellColorGrid [[texture(1)]],
    texture2d<float, access::write> cellMetaGrid [[texture(2)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    sampler sourceSampler [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint gridW = cellColorGrid.get_width();
    uint gridH = cellColorGrid.get_height();
    if (gid.x >= gridW || gid.y >= gridH) {
        return;
    }

    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellSize = max(uniforms.cellSize, float2(1.0, 1.0));

    // Map local display cell UV into global multi-display span UV region.
    float2 localScreenCellUV = ((float2(gid) + 0.5) * cellSize) / viewport;
    float2 globalCellUV = uniforms.viewportRegion.xy + localScreenCellUV * uniforms.viewportRegion.zw;
    float2 sourceUV = (globalCellUV - 0.5) * uniforms.uvScale + 0.5;

    if (sourceUV.x < 0.0 || sourceUV.x > 1.0 || sourceUV.y < 0.0 || sourceUV.y > 1.0) {
        cellColorGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        cellMetaGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        return;
    }

    // 2x2 sub-cell box filter scaled by the span region for flicker-free luminance.
    float2 spanScale = uniforms.viewportRegion.zw * uniforms.uvScale;
    float2 halfCellUV = (0.25 * cellSize / viewport) * spanScale;
    float3 c0 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c1 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c2 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c3 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 cellRGB = 0.25 * (c0 + c1 + c2 + c3);

    float luma = clamp(luma709(cellRGB), 0.0, 1.0);

    // Local edge-contrast sharpening across neighboring cells for HD detail.
    float sharpness = uniforms.glyphInfo.y;
    if (sharpness > 0.001) {
        float2 stepUV = (cellSize / viewport) * spanScale;
        float lL = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-stepUV.x, 0.0), 0.0, 1.0)).rgb);
        float lR = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( stepUV.x, 0.0), 0.0, 1.0)).rgb);
        float lU = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(0.0, -stepUV.y), 0.0, 1.0)).rgb);
        float lD = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(0.0,  stepUV.y), 0.0, 1.0)).rgb);
        float neighborAvg = 0.25 * (lL + lR + lU + lD);
        luma = clamp(luma + sharpness * (luma - neighborAvg), 0.0, 1.0);
    }

    // Perceptual midtone curve calibrated so brightness=0.00 renders bright and punchy
    // while true black (<= 0.008) stays pure empty space.
    float baseLuma = luma <= 0.008 ? luma : pow(clamp(luma, 0.0, 1.0), 0.60);
    float tonedLuma = clamp((baseLuma - 0.5) * uniforms.contrast + 0.5 + uniforms.brightness * 0.55, 0.0, 1.0);
    if (uniforms.gamma > 0.0) {
        tonedLuma = pow(tonedLuma, 1.0 / uniforms.gamma);
    }
    tonedLuma = clamp(tonedLuma, 0.0, 1.0);

    // Mode 3 = inverted luminance.
    if (uniforms.colorMode == 3u) {
        tonedLuma = 1.0 - tonedLuma;
    }

    float rampCount = max(uniforms.glyphInfo.x, 1.0);
    float maxIndex = max(rampCount - 1.0, 0.0);
    float glyphIndex = clamp(round(tonedLuma * maxIndex), 0.0, maxIndex);

    // Luma-preserving saturation boost & stroke-brightness compensation.
    float colorLuma = luma709(cellRGB);
    float3 vibrantColor = max(mix(float3(colorLuma), cellRGB, uniforms.saturation), float3(0.0));
    float3 glyphColor = applyStrokeLift(vibrantColor);

    float3 foreground;
    float3 ambientSource = vibrantColor;
    switch (uniforms.colorMode) {
        case 0u: // monochrome
            foreground = float3(1.0);
            ambientSource = float3(tonedLuma);
            break;
        case 1u: // tinted
            foreground = uniforms.tintColor.rgb;
            ambientSource = uniforms.tintColor.rgb * tonedLuma;
            break;
        case 2u: // fullColor
            foreground = glyphColor;
            ambientSource = glyphColor * max(tonedLuma, 0.18);
            break;
        case 3u: // inverted
            foreground = uniforms.tintColor.rgb;
            ambientSource = uniforms.tintColor.rgb * tonedLuma;
            break;
        case 4u: // palette
            foreground = samplePalette(uniforms.paletteID, tonedLuma);
            ambientSource = foreground * max(tonedLuma, 0.18);
            break;
        default:
            foreground = glyphColor;
            break;
    }

    // Apply exposure gain from brightness slider across all color modes.
    float exposureGain = max(0.10, 1.0 + uniforms.brightness * 0.75);
    foreground = foreground * exposureGain;
    ambientSource = ambientSource * exposureGain;

    float3 underlay = mix(uniforms.backgroundColor.rgb, ambientSource * 0.44, uniforms.backgroundBleed);
    cellColorGrid.write(float4(foreground, glyphIndex), gid);
    cellMetaGrid.write(float4(underlay, 1.0), gid);
}

static inline half3 applyStrokeLiftHalf(half3 vibrantColor) {
    half maxCh = max(max(vibrantColor.r, vibrantColor.g), vibrantColor.b);
    if (maxCh <= 0.002h) {
        return vibrantColor;
    }
    half lifted = min(1.55h, maxCh * 1.90h + 0.36h);
    return (vibrantColor / maxCh) * mix(maxCh, lifted, 0.90h);
}

// Pass 2: Lightweight per-pixel glyph composite using precomputed cell grids and FP16 color math.
fragment float4 asciiFragment(
    VertexOut in [[stage_in]],
    texture2d<half, access::sample> sourceTexture [[texture(0)]],
    texture2d_array<half, access::sample> glyphAtlas [[texture(1)]],
    texture2d<half, access::read> cellColorGrid [[texture(2)]],
    texture2d<half, access::read> cellMetaGrid [[texture(3)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    sampler sourceSampler [[sampler(0)]],
    sampler glyphSampler [[sampler(1)]]
) {
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 pixelPos = in.uv * viewport;
    float2 cellSize = max(uniforms.cellSize, float2(1.0, 1.0));
    float2 cellPos = pixelPos / cellSize;
    uint2 cellCoord = uint2(clamp(floor(cellPos), float2(0.0), float2(float(cellColorGrid.get_width() - 1), float(cellColorGrid.get_height() - 1))));
    float2 localUV = fract(cellPos);

    half4 meta = cellMetaGrid.read(cellCoord);
    if (meta.a < 0.5h) {
        return float4(uniforms.backgroundColor.rgb, 1.0);
    }

    half4 cellColor = cellColorGrid.read(cellCoord);
    uint glyphIndex = uint(max(0.0h, round(cellColor.a)));
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex).r;
    if (glyphAlpha <= 0.004h) {
        return float4(float3(meta.rgb), 1.0);
    }

    half3 foreground = cellColor.rgb;
    if (uniforms.perPixelColor == 1u && uniforms.colorMode == 2u) {
        float2 globalPixelUV = uniforms.viewportRegion.xy + in.uv * uniforms.viewportRegion.zw;
        float2 pixelSourceUV = clamp((globalPixelUV - 0.5) * uniforms.uvScale + 0.5, 0.0, 1.0);
        half3 pixelRGB = sourceTexture.sample(sourceSampler, pixelSourceUV).rgb;
        half pLuma = dot(pixelRGB, half3(0.2126h, 0.7152h, 0.0722h));
        half3 pVibrant = max(mix(half3(pLuma), pixelRGB, half(uniforms.saturation)), half3(0.0h));
        half exposureGain = max(0.10h, half(1.0 + uniforms.brightness * 0.75));
        foreground = mix(foreground, applyStrokeLiftHalf(pVibrant) * exposureGain, 0.75h);
    }

    half3 finalRGB = mix(meta.rgb, foreground, glyphAlpha);
    return float4(float3(finalRGB), 1.0);
}
