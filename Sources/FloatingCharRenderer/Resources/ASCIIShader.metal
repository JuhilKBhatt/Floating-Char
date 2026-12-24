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

struct SourceMaskParams {
    uint sourceSlice;
    uint maskSlice0;
    uint maskSlice1;
    uint maskMode;          // 0=full, 1=subjectOnly, 2=backgroundOnly
    uint hasMask;           // 0 or 1
    float maskBlend;        // 0.0...1.0 temporal interpolation
    float subjectBackdrop;  // 0.0...1.0 per-pixel interior contrast backdrop
    float reserved;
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

static inline float3 sampleNV12(
    texture2d_array<float, access::sample> yTex,
    texture2d_array<float, access::sample> cbcrTex,
    sampler s,
    float2 uv,
    uint slice
) {
    // Rec. 709 full-range (0..255 luma & chroma) -> RGB
    float y = yTex.sample(s, uv, slice).r;
    float2 cbcr = cbcrTex.sample(s, uv, slice).rg - 0.5019608;
    float r = y + 1.5748 * cbcr.y;
    float g = y - 0.187324 * cbcr.x - 0.468124 * cbcr.y;
    float b = y + 1.8556 * cbcr.x;
    return clamp(float3(r, g, b), 0.0, 1.0);
}

static inline half3 sampleNV12Half(
    texture2d_array<half, access::sample> yTex,
    texture2d_array<half, access::sample> cbcrTex,
    sampler s,
    float2 uv,
    uint slice
) {
    half y = yTex.sample(s, uv, slice).r;
    half2 cbcr = cbcrTex.sample(s, uv, slice).rg - 0.50196h;
    half r = y + 1.5748h * cbcr.y;
    half g = y - 0.1873h * cbcr.x - 0.4681h * cbcr.y;
    half b = y + 1.8556h * cbcr.x;
    return clamp(half3(r, g, b), half3(0.0h), half3(1.0h));
}

static inline void writeCellFromSamples(
    float3 cellRGB,
    float lL, float lR, float lU, float lD,
    float cellMask,
    constant ASCIIUniforms& uniforms,
    texture2d<float, access::write> cellColorGrid,
    texture2d<float, access::write> cellMetaGrid,
    uint2 gid
) {
    float luma = clamp(luma709(cellRGB), 0.0, 1.0);

    // Local edge-contrast sharpening across neighboring cells for HD detail.
    float sharpness = uniforms.glyphInfo.y;
    if (sharpness > 0.001) {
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

    if (uniforms.colorMode == 3u) {
        tonedLuma = 1.0 - tonedLuma;
    }

    float rampCount = max(uniforms.glyphInfo.x, 1.0);
    float maxIndex = max(rampCount - 1.0, 0.0);
    float glyphIndex = clamp(round(tonedLuma * maxIndex), 0.0, maxIndex);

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

    float exposureGain = max(0.10, 1.0 + uniforms.brightness * 0.75);
    foreground = foreground * exposureGain;
    ambientSource = ambientSource * exposureGain;

    float3 underlay = mix(uniforms.backgroundColor.rgb, ambientSource * 0.44, uniforms.backgroundBleed);
    cellColorGrid.write(float4(foreground, glyphIndex), gid);
    cellMetaGrid.write(float4(underlay, clamp(cellMask, 0.02, 1.0)), gid);
}

static inline float sampleMaskAtUV(
    texture2d_array<float, access::sample> maskArray,
    sampler s,
    float2 uv,
    constant SourceMaskParams& params
) {
    float2 cUV = clamp(uv, 0.0, 1.0);
    float m0 = maskArray.sample(s, cUV, params.maskSlice0).r;
    float m = params.maskBlend > 0.001
        ? mix(m0, maskArray.sample(s, cUV, params.maskSlice1).r, params.maskBlend)
        : m0;
    return (params.maskMode == 2u) ? (1.0 - m) : m;
}

static inline float sampleCellMask(
    texture2d_array<float, access::sample> maskArray,
    sampler s,
    float2 sourceUV,
    float2 halfCellUV,
    constant SourceMaskParams& params
) {
    if (params.maskMode == 0u || params.hasMask == 0u) {
        return 1.0;
    }
    // Check center and all 4 full cell corners (halfCellUV is 0.25 * cellSize) so thin
    // diagonal wings, feathers, and swords always emit valid glyph data in Pass 1.
    float2 corner = halfCellUV * 2.0;
    float mCenter = sampleMaskAtUV(maskArray, s, sourceUV, params);
    float m0 = sampleMaskAtUV(maskArray, s, sourceUV + float2(-corner.x, -corner.y), params);
    float m1 = sampleMaskAtUV(maskArray, s, sourceUV + float2( corner.x, -corner.y), params);
    float m2 = sampleMaskAtUV(maskArray, s, sourceUV + float2(-corner.x,  corner.y), params);
    float m3 = sampleMaskAtUV(maskArray, s, sourceUV + float2( corner.x,  corner.y), params);
    float peakMask = max(mCenter, max(max(m0, m1), max(m2, m3)));
    return peakMask <= 0.01 ? 0.0 : 1.0;
}

static inline bool cellSourceBounds(
    uint2 gid,
    uint gridW,
    uint gridH,
    constant ASCIIUniforms& uniforms,
    thread float2& sourceUV,
    thread float2& halfCellUV,
    thread float2& stepUV
) {
    if (gid.x >= gridW || gid.y >= gridH) {
        return false;
    }
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellSize = max(uniforms.cellSize, float2(1.0, 1.0));
    float2 localScreenCellUV = ((float2(gid) + 0.5) * cellSize) / viewport;
    float2 globalCellUV = uniforms.viewportRegion.xy + localScreenCellUV * uniforms.viewportRegion.zw;
    sourceUV = (globalCellUV - 0.5) * uniforms.uvScale + 0.5;
    if (sourceUV.x < 0.0 || sourceUV.x > 1.0 || sourceUV.y < 0.0 || sourceUV.y > 1.0) {
        return false;
    }
    float2 spanScale = uniforms.viewportRegion.zw * uniforms.uvScale;
    halfCellUV = (0.25 * cellSize / viewport) * spanScale;
    stepUV = (cellSize / viewport) * spanScale;
    return true;
}

// Pass 1A: Standard 2D texture (static photos, live video, streaming GIFs).
kernel void asciiCellCompute(
    texture2d<float, access::sample> sourceTexture [[texture(0)]],
    texture2d<float, access::write> cellColorGrid [[texture(1)]],
    texture2d<float, access::write> cellMetaGrid [[texture(2)]],
    texture2d_array<float, access::sample> maskArray [[texture(4)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint gridW = cellColorGrid.get_width();
    uint gridH = cellColorGrid.get_height();
    if (gid.x >= gridW || gid.y >= gridH) { return; }

    float2 sourceUV, halfCellUV, stepUV;
    if (!cellSourceBounds(gid, gridW, gridH, uniforms, sourceUV, halfCellUV, stepUV)) {
        cellColorGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        cellMetaGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        return;
    }

    float cellMask = sampleCellMask(maskArray, sourceSampler, sourceUV, halfCellUV, params);
    if (cellMask <= 0.01) {
        cellColorGrid.write(float4(0.0), gid);
        cellMetaGrid.write(float4(0.0, 0.0, 0.0, 2.0), gid);
        return;
    }

    float3 c0 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c1 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x, -halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c2 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 c3 = sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x,  halfCellUV.y), 0.0, 1.0)).rgb;
    float3 cellRGB = 0.25 * (c0 + c1 + c2 + c3);

    float lL = 0, lR = 0, lU = 0, lD = 0;
    if (uniforms.glyphInfo.y > 0.001) {
        lL = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(-stepUV.x, 0.0), 0.0, 1.0)).rgb);
        lR = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2( stepUV.x, 0.0), 0.0, 1.0)).rgb);
        lU = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(0.0, -stepUV.y), 0.0, 1.0)).rgb);
        lD = luma709(sourceTexture.sample(sourceSampler, clamp(sourceUV + float2(0.0,  stepUV.y), 0.0, 1.0)).rgb);
    }
    writeCellFromSamples(cellRGB, lL, lR, lU, lD, cellMask, uniforms, cellColorGrid, cellMetaGrid, gid);
}

// Pass 1B: Compact NV12 2D-array RAM frame bank (1.5 B/px).
kernel void asciiCellComputeNV12(
    texture2d_array<float, access::sample> sourceY [[texture(0)]],
    texture2d<float, access::write> cellColorGrid [[texture(1)]],
    texture2d<float, access::write> cellMetaGrid [[texture(2)]],
    texture2d_array<float, access::sample> sourceCbCr [[texture(3)]],
    texture2d_array<float, access::sample> maskArray [[texture(4)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint gridW = cellColorGrid.get_width();
    uint gridH = cellColorGrid.get_height();
    if (gid.x >= gridW || gid.y >= gridH) { return; }

    float2 sourceUV, halfCellUV, stepUV;
    if (!cellSourceBounds(gid, gridW, gridH, uniforms, sourceUV, halfCellUV, stepUV)) {
        cellColorGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        cellMetaGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        return;
    }

    float cellMask = sampleCellMask(maskArray, sourceSampler, sourceUV, halfCellUV, params);
    if (cellMask <= 0.01) {
        cellColorGrid.write(float4(0.0), gid);
        cellMetaGrid.write(float4(0.0, 0.0, 0.0, 2.0), gid);
        return;
    }

    uint sliceIndex = params.sourceSlice;
    float3 c0 = sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2(-halfCellUV.x, -halfCellUV.y), 0.0, 1.0), sliceIndex);
    float3 c1 = sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2( halfCellUV.x, -halfCellUV.y), 0.0, 1.0), sliceIndex);
    float3 c2 = sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2(-halfCellUV.x,  halfCellUV.y), 0.0, 1.0), sliceIndex);
    float3 c3 = sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2( halfCellUV.x,  halfCellUV.y), 0.0, 1.0), sliceIndex);
    float3 cellRGB = 0.25 * (c0 + c1 + c2 + c3);

    float lL = 0, lR = 0, lU = 0, lD = 0;
    if (uniforms.glyphInfo.y > 0.001) {
        lL = luma709(sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2(-stepUV.x, 0.0), 0.0, 1.0), sliceIndex));
        lR = luma709(sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2( stepUV.x, 0.0), 0.0, 1.0), sliceIndex));
        lU = luma709(sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2(0.0, -stepUV.y), 0.0, 1.0), sliceIndex));
        lD = luma709(sampleNV12(sourceY, sourceCbCr, sourceSampler, clamp(sourceUV + float2(0.0,  stepUV.y), 0.0, 1.0), sliceIndex));
    }
    writeCellFromSamples(cellRGB, lL, lR, lU, lD, cellMask, uniforms, cellColorGrid, cellMetaGrid, gid);
}

// Pass 1C: RGBA8 2D-array RAM frame bank (GIFs).
kernel void asciiCellComputeArray(
    texture2d_array<float, access::sample> sourceArray [[texture(0)]],
    texture2d<float, access::write> cellColorGrid [[texture(1)]],
    texture2d<float, access::write> cellMetaGrid [[texture(2)]],
    texture2d_array<float, access::sample> maskArray [[texture(4)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint gridW = cellColorGrid.get_width();
    uint gridH = cellColorGrid.get_height();
    if (gid.x >= gridW || gid.y >= gridH) { return; }

    float2 sourceUV, halfCellUV, stepUV;
    if (!cellSourceBounds(gid, gridW, gridH, uniforms, sourceUV, halfCellUV, stepUV)) {
        cellColorGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        cellMetaGrid.write(float4(uniforms.backgroundColor.rgb, 0.0), gid);
        return;
    }

    float cellMask = sampleCellMask(maskArray, sourceSampler, sourceUV, halfCellUV, params);
    if (cellMask <= 0.01) {
        cellColorGrid.write(float4(0.0), gid);
        cellMetaGrid.write(float4(0.0, 0.0, 0.0, 2.0), gid);
        return;
    }

    uint sliceIndex = params.sourceSlice;
    float3 c0 = sourceArray.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x, -halfCellUV.y), 0.0, 1.0), sliceIndex).rgb;
    float3 c1 = sourceArray.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x, -halfCellUV.y), 0.0, 1.0), sliceIndex).rgb;
    float3 c2 = sourceArray.sample(sourceSampler, clamp(sourceUV + float2(-halfCellUV.x,  halfCellUV.y), 0.0, 1.0), sliceIndex).rgb;
    float3 c3 = sourceArray.sample(sourceSampler, clamp(sourceUV + float2( halfCellUV.x,  halfCellUV.y), 0.0, 1.0), sliceIndex).rgb;
    float3 cellRGB = 0.25 * (c0 + c1 + c2 + c3);

    float lL = 0, lR = 0, lU = 0, lD = 0;
    if (uniforms.glyphInfo.y > 0.001) {
        lL = luma709(sourceArray.sample(sourceSampler, clamp(sourceUV + float2(-stepUV.x, 0.0), 0.0, 1.0), sliceIndex).rgb);
        lR = luma709(sourceArray.sample(sourceSampler, clamp(sourceUV + float2( stepUV.x, 0.0), 0.0, 1.0), sliceIndex).rgb);
        lU = luma709(sourceArray.sample(sourceSampler, clamp(sourceUV + float2(0.0, -stepUV.y), 0.0, 1.0), sliceIndex).rgb);
        lD = luma709(sourceArray.sample(sourceSampler, clamp(sourceUV + float2(0.0,  stepUV.y), 0.0, 1.0), sliceIndex).rgb);
    }
    writeCellFromSamples(cellRGB, lL, lR, lU, lD, cellMask, uniforms, cellColorGrid, cellMetaGrid, gid);
}

static inline half3 applyStrokeLiftHalf(half3 vibrantColor) {
    half maxCh = max(max(vibrantColor.r, vibrantColor.g), vibrantColor.b);
    if (maxCh <= 0.002h) {
        return vibrantColor;
    }
    half lifted = min(1.55h, maxCh * 1.90h + 0.36h);
    return (vibrantColor / maxCh) * mix(maxCh, lifted, 0.90h);
}

static inline float4 applyPerPixelTint(
    half3 baseForeground,
    half3 underlay,
    half glyphAlpha,
    half3 pixelRGB,
    constant ASCIIUniforms& uniforms
) {
    half pLuma = dot(pixelRGB, half3(0.2126h, 0.7152h, 0.0722h));
    half3 pVibrant = max(mix(half3(pLuma), pixelRGB, half(uniforms.saturation)), half3(0.0h));
    half exposureGain = max(0.10h, half(1.0 + uniforms.brightness * 0.75));
    half3 foreground = mix(baseForeground, applyStrokeLiftHalf(pVibrant) * exposureGain, 0.75h);
    return float4(float3(mix(underlay, foreground, glyphAlpha)), 1.0);
}

static inline float4 compositeMaskedFragment(
    half3 rawBg,
    half3 cellRGB,
    half3 metaRGB,
    half glyphAlpha,
    float2 pixelSourceUV,
    texture2d_array<half, access::sample> maskArray,
    sampler sourceSampler,
    constant ASCIIUniforms& uniforms,
    constant SourceMaskParams& params
) {
    half m0 = maskArray.sample(sourceSampler, pixelSourceUV, params.maskSlice0).r;
    half m1 = params.maskBlend > 0.001f
        ? maskArray.sample(sourceSampler, pixelSourceUV, params.maskSlice1).r
        : m0;
    half rawAlpha = mix(m0, m1, half(params.maskBlend));
    if (params.maskMode == 2u) {
        rawAlpha = 1.0h - rawAlpha;
    }
    half pixelMask = smoothstep(0.20h, 0.74h, rawAlpha);
    if (pixelMask <= 0.004h) {
        return float4(float3(rawBg), 1.0);
    }

    half backdrop = clamp(half(params.subjectBackdrop), 0.0h, 1.0h);
    half3 interiorBg = (uniforms.colorMode == 2u)
        ? (rawBg * (1.0h - 0.68h * backdrop))
        : mix(rawBg, metaRGB, backdrop);
    half3 cellBg = mix(rawBg, interiorBg, pixelMask);
    half effectiveAlpha = glyphAlpha * pixelMask;
    if (effectiveAlpha <= 0.004h) {
        return float4(float3(cellBg), 1.0);
    }
    if (uniforms.perPixelColor == 1u && uniforms.colorMode == 2u) {
        return applyPerPixelTint(cellRGB, cellBg, effectiveAlpha, rawBg, uniforms);
    }
    return float4(float3(mix(cellBg, cellRGB, effectiveAlpha)), 1.0);
}

// Pass 2A: Standard 2D texture fragment composite.
fragment float4 asciiFragment(
    VertexOut in [[stage_in]],
    texture2d<half, access::sample> sourceTexture [[texture(0)]],
    texture2d_array<half, access::sample> glyphAtlas [[texture(1)]],
    texture2d<half, access::read> cellColorGrid [[texture(2)]],
    texture2d<half, access::read> cellMetaGrid [[texture(3)]],
    texture2d_array<half, access::sample> maskArray [[texture(5)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    sampler glyphSampler [[sampler(1)]]
) {
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellPos = (in.uv * viewport) / max(uniforms.cellSize, float2(1.0, 1.0));
    uint2 cellCoord = uint2(clamp(floor(cellPos), float2(0.0), float2(float(cellColorGrid.get_width() - 1), float(cellColorGrid.get_height() - 1))));
    float2 localUV = fract(cellPos);

    half4 meta = cellMetaGrid.read(cellCoord);
    if (meta.a < 0.005h) { return float4(uniforms.backgroundColor.rgb, 1.0); }

    float2 globalPixelUV = uniforms.viewportRegion.xy + in.uv * uniforms.viewportRegion.zw;
    float2 pixelSourceUV = clamp((globalPixelUV - 0.5) * uniforms.uvScale + 0.5, 0.0, 1.0);

    // Sentinel meta.a > 1.5 means pure smooth original media (skip glyph atlas).
    if (meta.a > 1.5h) {
        return float4(float3(sourceTexture.sample(sourceSampler, pixelSourceUV).rgb), 1.0);
    }

    half4 cellColor = cellColorGrid.read(cellCoord);
    uint glyphIndex = uint(max(0.0h, round(cellColor.a)));
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex).r;

    if (params.maskMode != 0u && params.hasMask != 0u) {
        half3 rawBg = sourceTexture.sample(sourceSampler, pixelSourceUV).rgb;
        return compositeMaskedFragment(rawBg, cellColor.rgb, meta.rgb, glyphAlpha, pixelSourceUV, maskArray, sourceSampler, uniforms, params);
    }

    if (glyphAlpha <= 0.004h) { return float4(float3(meta.rgb), 1.0); }
    if (uniforms.perPixelColor == 1u && uniforms.colorMode == 2u) {
        half3 pixelRGB = sourceTexture.sample(sourceSampler, pixelSourceUV).rgb;
        return applyPerPixelTint(cellColor.rgb, meta.rgb, glyphAlpha, pixelRGB, uniforms);
    }
    return float4(float3(mix(meta.rgb, cellColor.rgb, glyphAlpha)), 1.0);
}

// Pass 2B: NV12 2D-array RAM frame bank fragment composite.
fragment float4 asciiFragmentNV12(
    VertexOut in [[stage_in]],
    texture2d_array<half, access::sample> sourceY [[texture(0)]],
    texture2d_array<half, access::sample> glyphAtlas [[texture(1)]],
    texture2d<half, access::read> cellColorGrid [[texture(2)]],
    texture2d<half, access::read> cellMetaGrid [[texture(3)]],
    texture2d_array<half, access::sample> sourceCbCr [[texture(4)]],
    texture2d_array<half, access::sample> maskArray [[texture(5)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    sampler glyphSampler [[sampler(1)]]
) {
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellPos = (in.uv * viewport) / max(uniforms.cellSize, float2(1.0, 1.0));
    uint2 cellCoord = uint2(clamp(floor(cellPos), float2(0.0), float2(float(cellColorGrid.get_width() - 1), float(cellColorGrid.get_height() - 1))));
    float2 localUV = fract(cellPos);

    half4 meta = cellMetaGrid.read(cellCoord);
    if (meta.a < 0.005h) { return float4(uniforms.backgroundColor.rgb, 1.0); }

    uint sliceIndex = params.sourceSlice;
    float2 globalPixelUV = uniforms.viewportRegion.xy + in.uv * uniforms.viewportRegion.zw;
    float2 pixelSourceUV = clamp((globalPixelUV - 0.5) * uniforms.uvScale + 0.5, 0.0, 1.0);

    if (meta.a > 1.5h) {
        return float4(float3(sampleNV12Half(sourceY, sourceCbCr, sourceSampler, pixelSourceUV, sliceIndex)), 1.0);
    }

    half4 cellColor = cellColorGrid.read(cellCoord);
    uint glyphIndex = uint(max(0.0h, round(cellColor.a)));
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex).r;

    if (params.maskMode != 0u && params.hasMask != 0u) {
        half3 rawBg = sampleNV12Half(sourceY, sourceCbCr, sourceSampler, pixelSourceUV, sliceIndex);
        return compositeMaskedFragment(rawBg, cellColor.rgb, meta.rgb, glyphAlpha, pixelSourceUV, maskArray, sourceSampler, uniforms, params);
    }

    if (glyphAlpha <= 0.004h) { return float4(float3(meta.rgb), 1.0); }
    if (uniforms.perPixelColor == 1u && uniforms.colorMode == 2u) {
        half3 pixelRGB = sampleNV12Half(sourceY, sourceCbCr, sourceSampler, pixelSourceUV, sliceIndex);
        return applyPerPixelTint(cellColor.rgb, meta.rgb, glyphAlpha, pixelRGB, uniforms);
    }
    return float4(float3(mix(meta.rgb, cellColor.rgb, glyphAlpha)), 1.0);
}

// Pass 2C: RGBA8 2D-array RAM frame bank fragment composite (GIFs).
fragment float4 asciiFragmentArray(
    VertexOut in [[stage_in]],
    texture2d_array<half, access::sample> sourceArray [[texture(0)]],
    texture2d_array<half, access::sample> glyphAtlas [[texture(1)]],
    texture2d<half, access::read> cellColorGrid [[texture(2)]],
    texture2d<half, access::read> cellMetaGrid [[texture(3)]],
    texture2d_array<half, access::sample> maskArray [[texture(5)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant SourceMaskParams& params [[buffer(1)]],
    sampler sourceSampler [[sampler(0)]],
    sampler glyphSampler [[sampler(1)]]
) {
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellPos = (in.uv * viewport) / max(uniforms.cellSize, float2(1.0, 1.0));
    uint2 cellCoord = uint2(clamp(floor(cellPos), float2(0.0), float2(float(cellColorGrid.get_width() - 1), float(cellColorGrid.get_height() - 1))));
    float2 localUV = fract(cellPos);

    half4 meta = cellMetaGrid.read(cellCoord);
    if (meta.a < 0.005h) { return float4(uniforms.backgroundColor.rgb, 1.0); }

    uint sliceIndex = params.sourceSlice;
    float2 globalPixelUV = uniforms.viewportRegion.xy + in.uv * uniforms.viewportRegion.zw;
    float2 pixelSourceUV = clamp((globalPixelUV - 0.5) * uniforms.uvScale + 0.5, 0.0, 1.0);

    if (meta.a > 1.5h) {
        return float4(float3(sourceArray.sample(sourceSampler, pixelSourceUV, sliceIndex).rgb), 1.0);
    }

    half4 cellColor = cellColorGrid.read(cellCoord);
    uint glyphIndex = uint(max(0.0h, round(cellColor.a)));
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex).r;

    if (params.maskMode != 0u && params.hasMask != 0u) {
        half3 rawBg = sourceArray.sample(sourceSampler, pixelSourceUV, sliceIndex).rgb;
        return compositeMaskedFragment(rawBg, cellColor.rgb, meta.rgb, glyphAlpha, pixelSourceUV, maskArray, sourceSampler, uniforms, params);
    }

    if (glyphAlpha <= 0.004h) { return float4(float3(meta.rgb), 1.0); }
    if (uniforms.perPixelColor == 1u && uniforms.colorMode == 2u) {
        half3 pixelRGB = sourceArray.sample(sourceSampler, pixelSourceUV, sliceIndex).rgb;
        return applyPerPixelTint(cellColor.rgb, meta.rgb, glyphAlpha, pixelRGB, uniforms);
    }
    return float4(float3(mix(meta.rgb, cellColor.rgb, glyphAlpha)), 1.0);
}
