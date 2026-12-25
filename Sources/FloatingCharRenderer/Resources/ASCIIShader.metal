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
    float2 dUVdx = dfdx(cellPos);
    float2 dUVdy = dfdy(cellPos);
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
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex, gradient2d(dUVdx, dUVdy)).r;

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
    float2 dUVdx = dfdx(cellPos);
    float2 dUVdy = dfdy(cellPos);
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
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex, gradient2d(dUVdx, dUVdy)).r;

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
    float2 dUVdx = dfdx(cellPos);
    float2 dUVdy = dfdy(cellPos);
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
    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex, gradient2d(dUVdx, dUVdy)).r;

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

// MARK: - Procedural Built-In Preset Wallpapers (0 MB media RAM, pure GPU)

struct ProceduralParams {
    uint presetID;        // 0=sakuraTree, 1=autumnGinkgo, 2=midnightAurora, 3=digitalRain
    float time;           // elapsed animation seconds
    float aspect;         // framingViewportWidth / framingViewportHeight
    float reserved0;
    float4 reserved1;
};

// Fixed glyph index ranges matching BuiltInWallpaperPreset.proceduralGlyphRamp (56 chars):
//   0:      ' ' (empty)
//   1..10:  |/\\:;!irvx        (bark & directional branches)
//   11..32: .,'~-+*coeasunyYVX08%@ (foliage & blossom density, airy -> dense)
//   33..42: .,'*~+ovyx         (falling petals & stars)
//   43..52: -_~=.,/\\*o        (ground horizon & settled petals)
//   53..55: #1:                (rain & accents)

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static inline float2 hash22(float2 p) {
    float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.xx + p3.yz) * p3.zy);
}

static inline float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float fbm2D(float2 p) {
    float sum = 0.0;
    float amp = 0.5;
    float2 shift = float2(37.2, 17.9);
    for (int i = 0; i < 4; ++i) {
        sum += amp * valueNoise(p);
        p = p * 2.03 + shift;
        amp *= 0.5;
    }
    return sum;
}

static inline float sdSegment(float2 p, float2 a, float2 b, thread float& tOut) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    tOut = h;
    return length(pa - ba * h);
}

static inline float3 applyPresetColorMode(
    float3 baseColor,
    float luma,
    constant ASCIIUniforms& uniforms
) {
    float t = clamp(luma, 0.0, 1.0);
    float toned = clamp((t - 0.5) * uniforms.contrast + 0.5 + uniforms.brightness * 0.45, 0.0, 1.0);
    if (uniforms.gamma > 0.0) {
        toned = pow(toned, 1.0 / uniforms.gamma);
    }
    float exposureGain = max(0.15, 1.0 + uniforms.brightness * 0.65);

    float3 outColor;
    switch (uniforms.colorMode) {
        case 0u: // monochrome
            outColor = float3(toned);
            break;
        case 1u: // tinted
            outColor = uniforms.tintColor.rgb * max(0.18, toned);
            break;
        case 3u: // inverted
            outColor = uniforms.tintColor.rgb * max(0.18, 1.0 - toned);
            break;
        case 4u: // palette
            outColor = samplePalette(uniforms.paletteID, toned);
            break;
        default: { // fullColor (preserve signature preset palette + saturation/contrast)
            float cLuma = luma709(baseColor);
            float3 sat = max(mix(float3(cLuma), baseColor, uniforms.saturation), float3(0.0));
            float contrastFactor = max(0.35, uniforms.contrast);
            outColor = clamp((sat - 0.5) * mix(1.0, contrastFactor, 0.45) + 0.5 + uniforms.brightness * 0.20, 0.0, 1.6);
            break;
        }
    }
    return clamp(outColor * exposureGain, 0.0, 2.0);
}

static inline float pickBarkGlyph(float2 a, float2 b, float randVal) {
    float2 dir = normalize(b - a + float2(1e-5, -1e-5));
    float slope = dir.x / max(abs(dir.y), 0.12);
    if (randVal > 0.90) { return 10.0; }       // 'x' knot/bark cross
    if (randVal > 0.80) { return 9.0; }        // 'v' grain
    if (randVal > 0.72) { return 8.0; }        // 'r' fork hint
    if (slope > 0.42) { return (randVal > 0.35) ? 2.0 : 8.0; }   // '/' leaning right
    if (slope < -0.42) { return (randVal > 0.35) ? 3.0 : 9.0; }  // '\\' leaning left
    if (randVal > 0.50) { return 1.0; }        // '|'
    if (randVal > 0.28) { return 4.0; }        // ':'
    if (randVal > 0.14) { return 7.0; }        // 'i'
    return 6.0;                                // '!'
}

static inline float testBranch(
    float2 p,
    float2 a,
    float2 b,
    float rStart,
    float rEnd,
    thread float& bestEdge,
    thread float2& bestA,
    thread float2& bestB,
    thread float& bestT
) {
    float t = 0.0;
    float d = sdSegment(p, a, b, t);
    float radius = mix(rStart, rEnd, t);
    float score = radius - d;
    if (score > bestEdge) {
        bestEdge = score;
        bestA = a;
        bestB = b;
        bestT = t;
    }
    return score;
}

static inline void evalLobe(
    float2 p,
    float2 center,
    float2 radii,
    float angle,
    float groundY,
    float time,
    float phase,
    float weight,
    thread float& density,
    thread float& shadeAccum,
    thread float& weightAccum
) {
    // Slow, localized traveling breeze wave: zero motion at trunk base, ~1-2 cells at outer tips.
    float heightWeight = pow(clamp((groundY - center.y) / 0.72, 0.0, 1.0), 1.45);
    float gust = sin(time * 0.55 - center.x * 2.6 + phase * 0.35) * 0.65
               + sin(time * 0.92 - center.x * 1.3 + 1.4) * 0.35;
    float localSwayX = 0.009 * heightWeight * gust;
    float localSwayY = 0.002 * heightWeight * cos(time * 0.68 - center.x * 2.0 + phase * 0.5);
    float2 q = p - (center + float2(localSwayX, localSwayY));
    float ca = cos(angle);
    float sa = sin(angle);
    float2 r = float2(q.x * ca - q.y * sa, q.x * sa + q.y * ca) / radii;
    float dist2 = dot(r, r);
    if (dist2 < 1.35) {
        float val = clamp(1.0 - dist2, 0.0, 1.0) * weight;
        if (val > density) {
            density = val;
        }
        // Soft volumetric overlap + upper-left sunlit cue per lobe
        float lobeShade = clamp(0.56 - r.y * 0.34 - r.x * 0.18 + val * 0.22, 0.05, 1.0);
        shadeAccum += lobeShade * val;
        weightAccum += val;
    }
}

static inline void evaluateTreePreset(
    uint2 gid,
    float2 globalUV,
    float aspect,
    float time,
    bool isSakura,
    constant ASCIIUniforms& uniforms,
    thread float3& outRGB,
    thread float& outGlyph,
    thread float& outUnderlayScale
) {
    float clampedAspect = clamp(aspect, 1.0, 2.2);
    float px = (globalUV.x - 0.5) * clampedAspect;
    float py = globalUV.y;
    float2 p = float2(px, py);

    float groundY = 0.875;
    // Slow traveling breeze wave for outer twig tips & foliage texture (anchored at base/trunk).
    float gustField = sin(time * 0.55 - px * 2.6) * 0.65
                    + sin(time * 0.92 - px * 1.3 + 1.4) * 0.35;
    float tipHeight = pow(clamp((groundY - py) / 0.72, 0.0, 1.0), 1.65);
    float localBreeze = 0.0085 * tipHeight * gustField;

    float cellSeed = hash21(float2(gid) + 0.17);
    // Gentle, slow brightness wave across the canopy (never drives glyph selection -> zero strobing).
    float lightWave = 0.93 + 0.07 * sin(time * 0.70 - px * 3.0);

    outRGB = uniforms.backgroundColor.rgb;
    outGlyph = 0.0;
    outUnderlayScale = 0.0;

    // ---- 1. Stationary Trunk, Roots & Lower Forks (tiny flex only on outermost upper tips) ----
    float2 basePos = float2(0.0, groundY);
    float2 trunkMid = float2(isSakura ? -0.014 : -0.005, 0.70);
    float2 trunkTop = float2(isSakura ? 0.008 : 0.002, isSakura ? 0.54 : 0.52);

    float2 swTipL = float2(0.0045 * sin(time * 0.55 + 0.6), 0.0);
    float2 swTipR = float2(0.0045 * sin(time * 0.55 - 0.6), 0.0);

    float bestEdge = -10.0;
    float2 bestA = basePos;
    float2 bestB = trunkMid;
    float bestT = 0.0;

    // Root flare at base (100% stationary)
    testBranch(p, float2(-0.088, groundY + 0.018), float2(-0.024, groundY - 0.028), 0.013, 0.022, bestEdge, bestA, bestB, bestT);
    testBranch(p, float2( 0.092, groundY + 0.016), float2( 0.024, groundY - 0.028), 0.013, 0.022, bestEdge, bestA, bestB, bestT);
    testBranch(p, float2(-0.048, groundY + 0.022), float2(-0.010, groundY - 0.045), 0.016, 0.028, bestEdge, bestA, bestB, bestT);
    testBranch(p, float2( 0.052, groundY + 0.022), float2( 0.012, groundY - 0.045), 0.016, 0.028, bestEdge, bestA, bestB, bestT);

    // Main sinuous trunk (100% stationary)
    float trunkBaseR = isSakura ? 0.050 : 0.044;
    testBranch(p, basePos, trunkMid, trunkBaseR, 0.035, bestEdge, bestA, bestB, bestT);
    testBranch(p, trunkMid, trunkTop, 0.035, 0.025, bestEdge, bestA, bestB, bestT);

    if (isSakura) {
        // Wide, gracefully arched cherry-blossom boughs
        float2 forkL = float2(-0.155, 0.445);
        float2 forkR = float2( 0.165, 0.435);
        float2 forkC = float2(-0.012, 0.375);

        testBranch(p, trunkTop, forkL, 0.023, 0.014, bestEdge, bestA, bestB, bestT);
        testBranch(p, trunkTop, forkR, 0.022, 0.014, bestEdge, bestA, bestB, bestT);
        testBranch(p, trunkTop, forkC, 0.018, 0.011, bestEdge, bestA, bestB, bestT);

        // Secondary & weeping outer boughs (subtle <= 0.0045 flex only on outermost upper tips)
        testBranch(p, forkL, float2(-0.335, 0.405), 0.013, 0.006, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkL, float2(-0.275, 0.305), 0.012, 0.006, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2(-0.335, 0.405), float2(-0.445, 0.468) + swTipL, 0.007, 0.0035, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2(-0.275, 0.305), float2(-0.180, 0.228) + swTipL, 0.007, 0.0035, bestEdge, bestA, bestB, bestT);

        testBranch(p, forkR, float2( 0.340, 0.388), 0.013, 0.006, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkR, float2( 0.255, 0.278), 0.011, 0.0055, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2( 0.340, 0.388), float2( 0.450, 0.448) + swTipR, 0.007, 0.0035, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2( 0.255, 0.278), float2( 0.150, 0.215) + swTipR, 0.007, 0.0035, bestEdge, bestA, bestB, bestT);

        testBranch(p, forkC, float2(-0.105, 0.242) + swTipL * 0.8, 0.010, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkC, float2( 0.090, 0.228) + swTipR * 0.8, 0.0095, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2(-0.012, 0.580), float2(-0.195, 0.500), 0.011, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2( 0.008, 0.560), float2( 0.205, 0.490), 0.011, 0.0045, bestEdge, bestA, bestB, bestT);
    } else {
        // Stately dome ginkgo branches (homage to reference video)
        float2 forkL = float2(-0.125, 0.415);
        float2 forkR = float2( 0.130, 0.405);
        float2 forkC = float2( 0.000, 0.335);

        testBranch(p, trunkTop, forkL, 0.022, 0.013, bestEdge, bestA, bestB, bestT);
        testBranch(p, trunkTop, forkR, 0.022, 0.013, bestEdge, bestA, bestB, bestT);
        testBranch(p, trunkTop, forkC, 0.018, 0.011, bestEdge, bestA, bestB, bestT);

        testBranch(p, forkL, float2(-0.285, 0.355), 0.012, 0.0055, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkL, float2(-0.190, 0.250), 0.011, 0.005, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkR, float2( 0.290, 0.345), 0.012, 0.0055, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkR, float2( 0.200, 0.242), 0.011, 0.005, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkC, float2(-0.080, 0.195) + swTipL * 0.8, 0.010, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, forkC, float2( 0.088, 0.190) + swTipR * 0.8, 0.010, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2(-0.008, 0.570), float2(-0.195, 0.500), 0.011, 0.0045, bestEdge, bestA, bestB, bestT);
        testBranch(p, float2( 0.006, 0.558), float2( 0.200, 0.492), 0.011, 0.0045, bestEdge, bestA, bestB, bestT);
    }

    float barkGrain = valueNoise(float2(px * 44.0, py * 18.0));
    bool hasBark = (bestEdge > 0.0);
    if (hasBark) {
        float2 bDir = normalize(bestB - bestA + float2(1e-5, -1e-5));
        float2 perp = float2(-bDir.y, bDir.x);
        float side = clamp(dot(p - mix(bestA, bestB, bestT), perp) / 0.032, -1.0, 1.0);
        float rimLight = clamp(0.58 - side * 0.36 + barkGrain * 0.22 - bestT * 0.10, 0.18, 1.0);
        float3 barkShadow = isSakura ? float3(0.36, 0.18, 0.23) : float3(0.34, 0.22, 0.12);
        float3 barkLit    = isSakura ? float3(0.74, 0.45, 0.49) : float3(0.70, 0.50, 0.26);
        outRGB = applyPresetColorMode(mix(barkShadow, barkLit, rimLight), rimLight * 0.70, uniforms);
        outGlyph = pickBarkGlyph(bestA, bestB, hash21(float2(gid) + 3.1));
        outUnderlayScale = 0.08;
    }

    // ---- 2. Volumetric Canopy Clusters with Gentle Localized Breeze Wave ----
    float density = 0.0;
    float shadeAccum = 0.0;
    float weightAccum = 0.0001;

    if (isSakura) {
        // Broad rounded Japanese cherry crown (no flat plateau or spike)
        evalLobe(p, float2(-0.04, 0.175), float2(0.145, 0.082), -0.06, groundY, time, 0.2, 0.94, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.09, 0.185), float2(0.128, 0.078),  0.14, groundY, time, 1.4, 0.92, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.18, 0.215), float2(0.132, 0.084), -0.20, groundY, time, 1.1, 0.92, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.21, 0.220), float2(0.125, 0.080),  0.22, groundY, time, 2.0, 0.91, density, shadeAccum, weightAccum);
        // Mid wide sweeping wings
        evalLobe(p, float2(-0.29, 0.305), float2(0.148, 0.092), -0.24, groundY, time, 2.9, 0.95, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.28, 0.295), float2(0.145, 0.090),  0.24, groundY, time, 3.7, 0.94, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.09, 0.295), float2(0.125, 0.078),  0.08, groundY, time, 4.4, 0.88, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.10, 0.305), float2(0.122, 0.076), -0.10, groundY, time, 5.1, 0.87, density, shadeAccum, weightAccum);
        // Outer cascading cherry blossom boughs
        evalLobe(p, float2(-0.39, 0.395), float2(0.132, 0.088), -0.32, groundY, time, 0.7, 0.93, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.39, 0.382), float2(0.136, 0.086),  0.30, groundY, time, 1.6, 0.92, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.22, 0.415), float2(0.122, 0.078),  0.08, groundY, time, 2.5, 0.86, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.23, 0.405), float2(0.126, 0.080), -0.10, groundY, time, 3.3, 0.86, density, shadeAccum, weightAccum);
        // Hanging weeping blossom tips framing the trunk
        evalLobe(p, float2(-0.46, 0.485), float2(0.088, 0.072), -0.35, groundY, time, 4.2, 0.82, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.46, 0.468), float2(0.092, 0.074),  0.34, groundY, time, 5.6, 0.84, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.31, 0.505), float2(0.094, 0.064), -0.12, groundY, time, 0.9, 0.80, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.32, 0.495), float2(0.096, 0.066),  0.14, groundY, time, 2.3, 0.80, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.15, 0.515), float2(0.078, 0.052),  0.05, groundY, time, 3.9, 0.72, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.17, 0.505), float2(0.082, 0.055), -0.05, groundY, time, 4.8, 0.74, density, shadeAccum, weightAccum);
        // Outer feathery edge puffs
        evalLobe(p, float2(-0.50, 0.405), float2(0.068, 0.054), -0.22, groundY, time, 3.1, 0.70, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.50, 0.388), float2(0.070, 0.056),  0.22, groundY, time, 0.5, 0.72, density, shadeAccum, weightAccum);
    } else {
        // Stately layered dome canopy for Autumn Ginkgo
        evalLobe(p, float2( 0.00, 0.165), float2(0.118, 0.084),  0.00, groundY, time, 0.3, 0.95, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.12, 0.215), float2(0.132, 0.090), -0.15, groundY, time, 1.2, 0.95, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.12, 0.215), float2(0.132, 0.090),  0.15, groundY, time, 2.1, 0.95, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.24, 0.315), float2(0.140, 0.096), -0.20, groundY, time, 3.0, 0.96, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.24, 0.315), float2(0.140, 0.096),  0.20, groundY, time, 3.9, 0.96, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.00, 0.305), float2(0.142, 0.090),  0.02, groundY, time, 4.7, 0.90, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.31, 0.425), float2(0.118, 0.088), -0.24, groundY, time, 0.8, 0.90, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.31, 0.425), float2(0.118, 0.088),  0.24, groundY, time, 1.7, 0.90, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.18, 0.460), float2(0.110, 0.080),  0.05, groundY, time, 2.6, 0.86, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.18, 0.460), float2(0.110, 0.080), -0.05, groundY, time, 3.4, 0.86, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.28, 0.540), float2(0.088, 0.068), -0.18, groundY, time, 4.3, 0.78, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.28, 0.540), float2(0.088, 0.068),  0.18, groundY, time, 5.2, 0.78, density, shadeAccum, weightAccum);
        evalLobe(p, float2(-0.15, 0.550), float2(0.075, 0.055),  0.08, groundY, time, 1.5, 0.72, density, shadeAccum, weightAccum);
        evalLobe(p, float2( 0.15, 0.550), float2(0.075, 0.055), -0.08, groundY, time, 2.9, 0.72, density, shadeAccum, weightAccum);
    }

    if (density > 0.04) {
        // Noise rides strictly with localBreeze so foliage never crawls or strobes in place.
        float2 noiseCoord = (p - float2(localBreeze, 0.0)) * float2(10.8, 12.2);
        float cloud = fbm2D(noiseCoord);
        float fineNoise = valueNoise(noiseCoord * 3.1);

        // Natural branch windows inside the crown so dark boughs peek through like the reference tree.
        float forkWindow = 1.0 - 0.58 * exp(-dot((p - float2(0.0, 0.46)) / float2(0.11, 0.095), (p - float2(0.0, 0.46)) / float2(0.11, 0.095)));
        float sideWinL = 1.0 - 0.42 * exp(-dot((p - float2(-0.17, 0.34)) / float2(0.07, 0.055), (p - float2(-0.17, 0.34)) / float2(0.07, 0.055)));
        float sideWinR = 1.0 - 0.44 * exp(-dot((p - float2( 0.18, 0.32)) / float2(0.075, 0.055), (p - float2( 0.18, 0.32)) / float2(0.075, 0.055)));
        float topWin = 1.0 - 0.32 * exp(-dot((p - float2(0.02, 0.25)) / float2(0.06, 0.045), (p - float2(0.02, 0.25)) / float2(0.06, 0.045)));
        float windowMask = forkWindow * sideWinL * sideWinR * topWin;

        float carved = density * windowMask - (1.0 - cloud) * 0.48 + (fineNoise - 0.5) * 0.16;
        float pocketMask = smoothstep(0.24, 0.42, cloud);
        float foliageAlpha = carved * pocketMask;

        // Allow strong bark in front of wispy inner/lower foliage for crisp 3D depth.
        bool barkInFront = hasBark && (py > 0.36) && (foliageAlpha < 0.42);
        if (!barkInFront && foliageAlpha > 0.065) {
            float avgShade = shadeAccum / weightAccum;
            float baseLit = clamp(avgShade * 0.80 + fineNoise * 0.24 + (0.46 - py) * 0.45, 0.0, 1.0);
            float litColor = clamp(pow(baseLit, 0.86) * lightWave, 0.0, 1.0);

            float3 baseColor;
            if (isSakura) {
                baseColor = ramp4(
                    float3(0.50, 0.15, 0.33), // deep plum-rosewood shadow
                    float3(0.95, 0.40, 0.64), // vibrant sakura rose
                    float3(1.00, 0.70, 0.85), // luminous blossom pink
                    float3(1.00, 0.94, 0.98), // sunlit white-pink highlight
                    litColor
                );
            } else {
                baseColor = ramp4(
                    float3(0.46, 0.25, 0.05), // deep bronze shadow
                    float3(0.86, 0.58, 0.15), // warm autumn ochre
                    float3(1.00, 0.84, 0.34), // golden ginkgo yellow
                    float3(1.00, 0.97, 0.76), // sunlit pale gold
                    litColor
                );
            }

            // Glyph choice uses only calm baseLit (zero time strobing).
            float densityPick = clamp(baseLit * 0.78 + foliageAlpha * 0.35 + (cellSeed - 0.5) * 0.20, 0.0, 1.0);
            float glyphIdx = 11.0 + clamp(round(densityPick * 21.0), 0.0, 21.0);
            outRGB = applyPresetColorMode(baseColor, litColor, uniforms);
            outGlyph = glyphIdx;
            outUnderlayScale = clamp(foliageAlpha * 0.16, 0.0, 0.14);
        }
    }

    // ---- 3. Subtle 100% Stationary Night Sky Starfield (Anchored Frame of Reference) ----
    if (outGlyph == 0.0 && py < groundY - 0.04 && cellSeed > 0.992) {
        float starPhase = fract(cellSeed * 137.3);
        float twinkle = 0.65 + 0.35 * sin(time * 0.90 + cellSeed * 40.0);
        float3 starColor = isSakura
            ? mix(float3(0.66, 0.68, 0.82), float3(0.96, 0.84, 0.90), starPhase)
            : mix(float3(0.64, 0.68, 0.78), float3(0.96, 0.90, 0.76), starPhase);
        outRGB = applyPresetColorMode(starColor * (0.48 * twinkle), 0.35 * twinkle, uniforms);
        outGlyph = (starPhase > 0.72) ? 38.0 : ((starPhase > 0.42) ? 36.0 : 33.0);
        outUnderlayScale = 0.0;
    }

    // ---- 4. 36 Independent Falling Petals Detaching from the Canopy ----
    // No full-screen grid scrolling: each petal follows its own slow curved arc.
    float halfCellX = 0.5 * (uniforms.cellSize.x / max(uniforms.viewportSize.x, 1.0)) * clampedAspect;
    float halfCellY = 0.5 * (uniforms.cellSize.y / max(uniforms.viewportSize.y, 1.0));

    for (int i = 0; i < 36; ++i) {
        float fi = float(i);
        float r0 = hash21(float2(fi * 1.37 + 3.1, 7.9));
        float r1 = hash21(float2(fi * 2.11 + 11.3, 19.7));
        float r2 = hash21(float2(fi * 3.07 + 23.9, 5.3));
        float r3 = hash21(float2(fi * 4.19 + 41.1, 13.1));

        float life = 7.5 + r0 * 7.0;              // 7.5..14.5 seconds per slow fall
        float u = fract(time / life + r1);        // staggered independent progress 0..1

        float spawnX = (r2 * 2.0 - 1.0) * 0.44;
        float spawnY = 0.20 + r3 * 0.30;
        float downwindDrift = (0.12 + r0 * 0.22) * u;
        float flutterFreq = 0.75 + r2 * 0.85;
        float flutterX = 0.014 * sin(time * flutterFreq + fi * 2.31);

        float petalX = spawnX + downwindDrift + flutterX;
        float petalY = spawnY + (groundY - spawnY) * u;

        if (abs(px - petalX) <= halfCellX && abs(py - petalY) <= halfCellY) {
            float fadeIn = smoothstep(0.0, 0.08, u);
            float fadeOut = smoothstep(1.0, 0.86, u);
            float alpha = fadeIn * fadeOut;
            if (alpha > 0.05 && (outGlyph == 0.0 || r3 > 0.62)) {
                float3 pColor = isSakura
                    ? mix(float3(0.96, 0.56, 0.76), float3(1.00, 0.92, 0.97), r2)
                    : mix(float3(0.94, 0.70, 0.24), float3(1.00, 0.95, 0.68), r2);
                outRGB = applyPresetColorMode(pColor * (0.65 + 0.40 * alpha), alpha, uniforms);
                outGlyph = 33.0 + floor(r1 * 9.99);
                outUnderlayScale = 0.02 * alpha;
            }
            break;
        }
    }

    // ---- 5. 100% Stationary Ground Horizon & Settled Blossom Petal Bed ----
    if (py >= groundY - 0.025 && py <= 0.975) {
        float gDepth = (py - (groundY - 0.025)) / 0.125; // 0..1 downward
        float horizonWidth = isSakura ? 0.84 : 0.76;
        float moundEnv = exp(-pow(px / (horizonWidth * mix(0.62, 1.0, gDepth)), 2.0) * 1.6);
        float gNoise = fbm2D(float2(px * 10.0, py * 36.0));
        float densityGround = moundEnv * smoothstep(0.0, 0.18, gDepth) * smoothstep(1.0, 0.55, gDepth);
        float petalChance = hash21(float2(gid) + float2(7.7, 2.3));

        if (!hasBark && densityGround > 0.14 && (gNoise * densityGround > 0.095 || petalChance > 0.92 - densityGround * 0.35)) {
            float isSettledPetal = step(0.56 - densityGround * 0.16, petalChance);
            float groundPulse = 0.93 + 0.07 * sin(time * 0.65 + cellSeed * 6.283);
            if (isSettledPetal > 0.5) {
                float3 petalBedColor = isSakura
                    ? mix(float3(0.76, 0.28, 0.50), float3(1.00, 0.72, 0.85), gNoise * groundPulse)
                    : mix(float3(0.68, 0.45, 0.12), float3(0.98, 0.84, 0.36), gNoise * groundPulse);
                outRGB = applyPresetColorMode(petalBedColor, clamp(0.45 + gNoise * 0.45, 0.0, 1.0), uniforms);
                // Scattered settled petals: '.', ',', '*', 'o'
                float pick = hash21(float2(gid) + 11.4);
                outGlyph = (pick < 0.35) ? 47.0 : (pick < 0.65 ? 48.0 : (pick < 0.85 ? 51.0 : 52.0));
            } else {
                float3 soilColor = isSakura
                    ? mix(float3(0.32, 0.16, 0.23), float3(0.56, 0.30, 0.40), gNoise)
                    : mix(float3(0.30, 0.20, 0.10), float3(0.54, 0.38, 0.18), gNoise);
                outRGB = applyPresetColorMode(soilColor, 0.28 + gNoise * 0.30, uniforms);
                // Structural ground strokes: '-', '_', '~', '=', '/', '\\'
                float pick = hash21(float2(gid) + 29.8);
                outGlyph = 43.0 + floor(pick * 5.99);
            }
            outUnderlayScale = 0.02;
        }
    }
}

static inline void evaluateAuroraPreset(
    uint2 gid,
    float2 globalUV,
    float aspect,
    float time,
    constant ASCIIUniforms& uniforms,
    thread float3& outRGB,
    thread float& outGlyph,
    thread float& outUnderlayScale
) {
    float x = globalUV.x * clamp(aspect, 1.0, 2.2);
    float y = globalUV.y;
    float cellSeed = hash21(float2(gid) + 0.53);

    outRGB = uniforms.backgroundColor.rgb;
    outGlyph = 0.0;
    outUnderlayScale = 0.0;

    // Distant layered alpine mountain ridges with crisp cyan rim glow
    float ridge1 = 0.74 - 0.11 * sin(x * 2.1 + 0.5) - 0.065 * cos(x * 4.7 - 0.4) - 0.028 * sin(x * 10.2);
    float ridge2 = 0.81 - 0.075 * cos(x * 3.2 + 1.2) - 0.036 * sin(x * 7.9);
    float lakeY = 0.845;

    // Subtle reflective northern-lights water ripples below the mountain line
    if (y >= lakeY) {
        float ry = (y - lakeY) / (1.0 - lakeY);
        float ripple = 0.5 + 0.5 * sin(y * 120.0 + time * 1.4 + fbm2D(float2(x * 5.0, y * 16.0)) * 4.0);
        float reflectionEnv = exp(-pow(x - 0.90, 2.0) * 1.25) * (1.0 - ry * 0.45);
        float reflIntensity = reflectionEnv * ripple;
        if (reflIntensity > 0.24) {
            float3 rCol = ramp4(
                float3(0.05, 0.22, 0.30),
                float3(0.08, 0.62, 0.52),
                float3(0.20, 0.72, 0.88),
                float3(0.56, 0.34, 0.86),
                clamp(ry * 0.7 + ripple * 0.3, 0.0, 1.0)
            );
            outRGB = applyPresetColorMode(rCol * (0.45 + 0.65 * reflIntensity), reflIntensity, uniforms);
            outGlyph = (reflIntensity > 0.62) ? 45.0 : ((reflIntensity > 0.42) ? 43.0 : 47.0);
        }
        return;
    }

    if (y > ridge2) {
        outRGB = applyPresetColorMode(float3(0.09, 0.13, 0.22), 0.16, uniforms);
        outGlyph = (cellSeed > 0.60) ? 43.0 : (cellSeed > 0.34 ? 44.0 : 47.0);
        return;
    }
    if (y > ridge1) {
        float edgeGlow = smoothstep(0.042, 0.0, y - ridge1);
        outRGB = applyPresetColorMode(mix(float3(0.08, 0.14, 0.24), float3(0.26, 0.76, 0.78), edgeGlow), 0.20 + edgeGlow * 0.38, uniforms);
        outGlyph = (edgeGlow > 0.38) ? 45.0 : (cellSeed > 0.50 ? 4.0 : (cellSeed > 0.28 ? 49.0 : 0.0));
        return;
    }

    // 3 flowing layered aurora curtains (emerald base -> luminous cyan -> violet-magenta spires)
    float waveA = 0.26 + 0.085 * sin(x * 1.85 + time * 0.28) + 0.040 * cos(x * 3.7 - time * 0.40);
    float waveB = 0.40 + 0.075 * cos(x * 1.45 - time * 0.24 + 1.1) + 0.036 * sin(x * 4.1 + time * 0.32);
    float waveC = 0.53 + 0.055 * sin(x * 2.35 + time * 0.18 + 2.4);

    float bandA = exp(-pow((y - waveA) / 0.135, 2.0) * 1.9);
    float bandB = exp(-pow((y - waveB) / 0.125, 2.0) * 2.1);
    float bandC = exp(-pow((y - waveC) / 0.105, 2.0) * 2.5);

    // Tall vertical magnetic curtain rays
    float rayNoise = fbm2D(float2(x * 9.2 + time * 0.16, y * 1.4 - time * 0.08));
    float rayStripes = 0.42 + 0.58 * sin(x * 32.0 + rayNoise * 6.0);
    float verticalTaper = smoothstep(0.02, 0.16, y) * smoothstep(ridge1, ridge1 - 0.14, y);
    float intensity = clamp((bandA * 0.95 + bandB * 0.90 + bandC * 0.58) * (0.48 + 0.52 * rayNoise) * (0.62 + 0.38 * rayStripes) * verticalTaper, 0.0, 1.0);

    if (intensity > 0.09) {
        float verticalHue = smoothstep(0.54, 0.12, y);
        float colorMix = clamp(verticalHue * 0.72 + bandA * 0.22 - bandC * 0.24, 0.0, 1.0);
        float3 col = ramp4(
            float3(0.06, 0.78, 0.48), // bright emerald lower hem
            float3(0.10, 0.96, 0.72), // electric aurora mint-green
            float3(0.24, 0.80, 1.00), // luminous Arctic cyan
            float3(0.78, 0.34, 1.00), // glowing violet-magenta upper spires
            colorMix
        );
        outRGB = applyPresetColorMode(col * (0.58 + 1.05 * intensity), intensity, uniforms);
        float gPick = clamp(intensity * 0.72 + (cellSeed - 0.5) * 0.36, 0.0, 1.0);
        outGlyph = (gPick < 0.20) ? 4.0 : (gPick < 0.44 ? 1.0 : (gPick < 0.62 ? 5.0 : (gPick < 0.78 ? 14.0 : (gPick < 0.90 ? 17.0 : 31.0))));
        return;
    }

    // Crisp stationary twinkling night-sky starfield
    if (cellSeed > 0.976) {
        float twinkle = 0.58 + 0.42 * sin(time * (1.2 + fract(cellSeed * 7.0) * 1.5) + cellSeed * 90.0);
        outRGB = applyPresetColorMode(mix(float3(0.72, 0.84, 1.0), float3(1.0, 0.96, 0.90), fract(cellSeed * 41.0)) * twinkle, twinkle, uniforms);
        outGlyph = (twinkle > 0.78) ? 36.0 : (twinkle > 0.55 ? 38.0 : 33.0);
    }
}

static inline void evaluateDigitalRainPreset(
    uint2 gid,
    float2 globalUV,
    float time,
    constant ASCIIUniforms& uniforms,
    thread float3& outRGB,
    thread float& outGlyph,
    thread float& outUnderlayScale
) {
    float cellH = max(uniforms.cellSize.y, 4.0);
    float rows = max(uniforms.viewportSize.y / cellH, 1.0);
    float col = float(gid.x);
    float row = float(gid.y);

    float colSeed = hash21(float2(col, 13.7));
    float speed = 6.0 + colSeed * 15.0;
    float trailLen = 10.0 + hash21(float2(col, 91.3)) * (rows * 0.42);
    float cycle = rows + trailLen + 6.0;
    float phase = hash21(float2(col, 29.1)) * cycle;

    float headY = fmod(time * speed + phase, cycle);
    float distBehind = headY - row;

    outRGB = uniforms.backgroundColor.rgb;
    outGlyph = 0.0;
    outUnderlayScale = 0.0;

    if (distBehind >= 0.0 && distBehind < trailLen) {
        float norm = 1.0 - (distBehind / trailLen);
        float isHead = step(distBehind, 1.25);
        float mutateRate = (isHead > 0.5) ? 10.0 : 2.2;
        float glyphRand = hash21(float2(col * 1.37, row * 2.13 + floor(time * mutateRate) * 0.71));

        float3 baseColor = (isHead > 0.5)
            ? float3(0.86, 1.00, 0.90)
            : ramp4(
                float3(0.01, 0.10, 0.04),
                float3(0.04, 0.44, 0.16),
                float3(0.16, 0.88, 0.36),
                float3(0.62, 1.00, 0.72),
                pow(norm, 1.25)
            );
        outRGB = applyPresetColorMode(baseColor, clamp(norm + isHead * 0.3, 0.0, 1.0), uniforms);
        outGlyph = (glyphRand > 0.85) ? (53.0 + floor(fract(glyphRand * 19.0) * 2.99)) : (11.0 + floor(glyphRand * 21.99));
        outUnderlayScale = (isHead > 0.5) ? 0.14 : norm * 0.06;
    } else {
        // Subtle ambient falling ghost column
        float ghost = hash21(float2(col, row + floor(time * 0.5)));
        if (ghost > 0.992) {
            outRGB = applyPresetColorMode(float3(0.05, 0.24, 0.10), 0.15, uniforms);
            outGlyph = 11.0;
        }
    }
}

kernel void proceduralCellCompute(
    texture2d<float, access::write> cellColorGrid [[texture(0)]],
    texture2d<float, access::write> cellMetaGrid [[texture(1)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    constant ProceduralParams& params [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint width = cellColorGrid.get_width();
    uint height = cellColorGrid.get_height();
    if (gid.x >= width || gid.y >= height) { return; }

    float2 cellCenterUV = ((float2(gid) + 0.5) * uniforms.cellSize) / max(uniforms.viewportSize, float2(1.0));
    float2 globalUV = uniforms.viewportRegion.xy + cellCenterUV * uniforms.viewportRegion.zw;

    float3 rgb = uniforms.backgroundColor.rgb;
    float glyphIdx = 0.0;
    float underlayScale = 0.0;

    switch (params.presetID) {
        case 0u:
            evaluateTreePreset(gid, globalUV, params.aspect, params.time, true, uniforms, rgb, glyphIdx, underlayScale);
            break;
        case 1u:
            evaluateTreePreset(gid, globalUV, params.aspect, params.time, false, uniforms, rgb, glyphIdx, underlayScale);
            break;
        case 2u:
            evaluateAuroraPreset(gid, globalUV, params.aspect, params.time, uniforms, rgb, glyphIdx, underlayScale);
            break;
        default:
            evaluateDigitalRainPreset(gid, globalUV, params.time, uniforms, rgb, glyphIdx, underlayScale);
            break;
    }

    cellColorGrid.write(float4(rgb, glyphIdx), gid);
    cellMetaGrid.write(float4(uniforms.backgroundColor.rgb, 1.0), gid);
}

fragment float4 asciiFragmentProcedural(
    VertexOut in [[stage_in]],
    texture2d_array<half, access::sample> glyphAtlas [[texture(1)]],
    texture2d<half, access::read> cellColorGrid [[texture(2)]],
    texture2d<half, access::read> cellMetaGrid [[texture(3)]],
    constant ASCIIUniforms& uniforms [[buffer(0)]],
    sampler glyphSampler [[sampler(1)]]
) {
    float2 viewport = max(uniforms.viewportSize, float2(1.0, 1.0));
    float2 cellPos = (in.uv * viewport) / max(uniforms.cellSize, float2(1.0, 1.0));
    uint2 cellCoord = uint2(clamp(floor(cellPos), float2(0.0), float2(float(cellColorGrid.get_width() - 1), float(cellColorGrid.get_height() - 1))));
    float2 dUVdx = dfdx(cellPos);
    float2 dUVdy = dfdy(cellPos);
    float2 localUV = fract(cellPos);

    half4 meta = cellMetaGrid.read(cellCoord);
    half4 cellColor = cellColorGrid.read(cellCoord);
    uint glyphIndex = uint(max(0.0h, round(cellColor.a)));
    if (glyphIndex == 0u) {
        return float4(float3(meta.rgb), 1.0);
    }

    half glyphAlpha = glyphAtlas.sample(glyphSampler, localUV, glyphIndex, gradient2d(dUVdx, dUVdy)).r;
    if (glyphAlpha <= 0.004h) {
        return float4(float3(meta.rgb), 1.0);
    }
    return float4(float3(mix(meta.rgb, cellColor.rgb, glyphAlpha)), 1.0);
}

// MARK: - 3D Honda CBR1000RR-R Fireblade Turntable Shader

struct FirebladeVertexIn {
    float3 position [[attribute(0)]];
    float3 normal [[attribute(1)]];
    float3 color [[attribute(2)]];
    float emissive [[attribute(3)]];
};

struct FirebladeUniforms {
    float4x4 modelViewProjection;
    float4x4 modelMatrix;
    float4x4 normalMatrix;
    float4 cameraPos;
};

struct FirebladeVertexOut {
    float4 position [[position]];
    float3 worldPos;
    float3 worldNormal;
    float3 color;
    float emissive;
};

vertex FirebladeVertexOut firebladeVertex(
    FirebladeVertexIn in [[stage_in]],
    constant FirebladeUniforms& u [[buffer(1)]]
) {
    FirebladeVertexOut out;
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    out.worldPos = (u.modelMatrix * float4(in.position, 1.0)).xyz;
    out.worldNormal = normalize((u.normalMatrix * float4(in.normal, 0.0)).xyz);
    out.color = in.color;
    out.emissive = in.emissive;
    return out;
}

fragment float4 firebladeFragment(
    FirebladeVertexOut in [[stage_in]],
    constant FirebladeUniforms& u [[buffer(1)]]
) {
    if (in.emissive > 0.5) {
        return float4(in.color * 1.25, 1.0);
    }
    float3 N = normalize(in.worldNormal);
    float3 V = normalize(u.cameraPos.xyz - in.worldPos);
    // Double-sided lighting safety for thin fairing/fender edges
    if (dot(N, V) < 0.0) { N = -N; }

    float3 keyDir  = normalize(float3( 0.55, 0.72, 0.65));
    float3 rimDir  = normalize(float3(-0.75, 0.45, -0.50));
    float3 fillDir = normalize(float3( 0.10, -0.60, 0.70));

    float keyDiff  = max(dot(N, keyDir), 0.0);
    float rimDiff  = max(dot(N, rimDir), 0.0);
    float fillDiff = max(dot(N, fillDir), 0.0);

    float3 H = normalize(keyDir + V);
    float spec = pow(max(dot(N, H), 0.0), 36.0) * 0.65;
    float fresnel = pow(1.0 - max(dot(N, V), 0.0), 2.8) * 0.52;

    float3 lit = in.color * (0.28 + 0.85 * keyDiff + 0.24 * fillDiff)
               + float3(0.75, 0.90, 1.00) * (0.42 * rimDiff + fresnel)
               + float3(1.00, 0.98, 0.95) * spec;
    return float4(clamp(lit, 0.0, 1.0), 1.0);
}
