#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Shared 16-byte aligned Uniform layout (matches Swift LogPipelineUniforms)
// ============================================================================
struct LogPipelineUniforms {
    // Offset 0 (16 bytes)
    uint inputTransferMode;    // 0 = HLG (BT.2100), 1 = PQ (ST.2084), 2 = SDR (BT.709), 3 = Linear Bayer RAW
    uint inputColorGamut;      // 0 = Rec.2020, 1 = Rec.709 / sRGB, 2 = Camera Native Matrix
    uint bayerPattern;         // 0 = RGGB, 1 = BGGR, 2 = GRBG, 3 = GBRG
    uint bakeLUTIntoRecording; // 0 = Record pure flat Apple Log, 1 = Bake active LUT into recording

    // Offset 16 (16 bytes)
    uint previewLUTMode;       // 0 = Off (Flat Apple Log), 1 = Built-in Apple Log -> Rec.709, 2 = Custom 3D .cube LUT
    float lutIntensity;        // 0.0 .. 1.0
    float exposureEV;          // Exposure compensation in stops (multiplier = exp2(exposureEV))
    float rawBlackLevel;       // 14-bit sensor black level (e.g. 528.0)

    // Offset 32 (16 bytes)
    float rawWhiteLevel;       // 14-bit sensor saturation white level (e.g. 16383.0)
    uint isFullRangeYCbCr;     // 0 = Video range (64..940, 64..960), 1 = Full range (0..1023)
    uint is8BitInput;          // 0 = 10-bit MSB-packed ('x420'), 1 = 8-bit ('420v'/'420f')
    uint reservedPad;

    // Offset 48 (16 bytes)
    float4 whiteBalanceGains;  // (rGain, gGain, bGain, 1.0)

    // Offset 64 (48 bytes) - 3x3 Camera-to-Rec.2020 matrix rows
    float4 camToRec2020Row0;
    float4 camToRec2020Row1;
    float4 camToRec2020Row2;

    // Offset 112 (32 bytes) - Custom 3D LUT domain bounds
    float4 lutDomainMin;
    float4 lutDomainMax;
};

// ============================================================================
// 1. Apple Log Profile White Paper Transfer Function & Analytical Inverse
// ============================================================================
constant float kAppleLog_R0    = -0.05641088f;
constant float kAppleLog_Rt    =  0.01f;
constant float kAppleLog_C     =  47.28711236f;
constant float kAppleLog_Beta  =  0.00964052f;
constant float kAppleLog_Gamma =  0.08550479f;
constant float kAppleLog_Delta =  0.69336945f;
constant float kAppleLog_Pt    =  0.20855534f; // c * (R_t - R_0)^2

inline float encodeAppleLogChannel(float R) {
    if (R < kAppleLog_R0) {
        return 0.0f;
    } else if (R < kAppleLog_Rt) {
        float d = R - kAppleLog_R0;
        return kAppleLog_C * d * d;
    } else {
        return kAppleLog_Gamma * log2(R + kAppleLog_Beta) + kAppleLog_Delta;
    }
}

inline float3 encodeAppleLog(float3 linearRec2020) {
    return clamp(float3(
        encodeAppleLogChannel(linearRec2020.r),
        encodeAppleLogChannel(linearRec2020.g),
        encodeAppleLogChannel(linearRec2020.b)
    ), 0.0f, 1.0f);
}

inline float decodeAppleLogChannel(float P) {
    if (P <= 0.0f) {
        return kAppleLog_R0;
    } else if (P < kAppleLog_Pt) {
        return sqrt(P / kAppleLog_C) + kAppleLog_R0;
    } else {
        return exp2((P - kAppleLog_Delta) / kAppleLog_Gamma) - kAppleLog_Beta;
    }
}

inline float3 decodeAppleLog(float3 appleLog) {
    return float3(
        decodeAppleLogChannel(appleLog.r),
        decodeAppleLogChannel(appleLog.g),
        decodeAppleLogChannel(appleLog.b)
    );
}

// ============================================================================
// 2. Inverse Transfer Functions -> Scene-Referred Linear
// ============================================================================

// ITU-R BT.2100 HLG Inverse OETF -> Scene-Referred Linear
inline float hlgInverseOETFChannel(float ePrime) {
    const float a = 0.17883277f;
    const float b = 0.28466892f; // 1 - 4a
    const float c = 0.55991073f; // 0.5 - a * ln(4a)
    float v = max(ePrime, 0.0f);
    if (v <= 0.5f) {
        return (v * v) / 3.0f;
    } else {
        return (exp((v - c) / a) + b) / 12.0f;
    }
}

inline float3 hlgToSceneLinear(float3 hlg) {
    // Map HLG 75% reference diffuse white (E ≈ 0.2647) to 1.0 scene reflectance
    // so 18% middle gray lands cleanly on Apple Log's 0.4883 anchor while keeping
    // the full ~3.8x (2+ stops) HLG headroom + sensor HDR stops intact.
    float3 scene = float3(
        hlgInverseOETFChannel(hlg.r),
        hlgInverseOETFChannel(hlg.g),
        hlgInverseOETFChannel(hlg.b)
    );
    return scene * 3.777f;
}

// SMPTE ST.2084 (PQ) EOTF -> Scene-Referred Linear (normalized to 203 nits SDR diffuse white)
inline float pqToLinearChannel(float pq) {
    const float m1 = 0.1593017578125f;
    const float m2 = 78.84375f;
    const float c1 = 0.8359375f;
    const float c2 = 18.8515625f;
    const float c3 = 18.6875f;
    float p = pow(max(pq, 0.0f), 1.0f / m2);
    float num = max(p - c1, 0.0f);
    float den = max(c2 - c3 * p, 1e-6f);
    float nits = 10000.0f * pow(num / den, 1.0f / m1);
    return nits / 203.0f;
}

// ITU-R BT.709 / sRGB Inverse OETF -> Linear
inline float bt709ToLinearChannel(float v) {
    float x = max(v, 0.0f);
    if (x < 0.081f) {
        return x / 4.5f;
    } else {
        return pow((x + 0.099f) / 1.099f, 1.0f / 0.45f);
    }
}

inline float3 toSceneLinearRec2020(float3 nonLinearRGB, constant LogPipelineUniforms &u) {
    float3 linearRGB;
    if (u.inputTransferMode == 0) {
        linearRGB = hlgToSceneLinear(nonLinearRGB);
    } else if (u.inputTransferMode == 1) {
        linearRGB = float3(
            pqToLinearChannel(nonLinearRGB.r),
            pqToLinearChannel(nonLinearRGB.g),
            pqToLinearChannel(nonLinearRGB.b)
        );
    } else {
        linearRGB = float3(
            bt709ToLinearChannel(nonLinearRGB.r),
            bt709ToLinearChannel(nonLinearRGB.g),
            bt709ToLinearChannel(nonLinearRGB.b)
        );
    }

    // Gamut conversion into Rec.2020 primaries
    float3 rec2020;
    if (u.inputColorGamut == 0) {
        rec2020 = linearRGB;
    } else if (u.inputColorGamut == 1) {
        // Rec.709 -> Rec.2020 (D65)
        rec2020 = float3(
            dot(float3(0.627404f, 0.329283f, 0.043313f), linearRGB),
            dot(float3(0.069097f, 0.919540f, 0.011362f), linearRGB),
            dot(float3(0.016391f, 0.088013f, 0.895595f), linearRGB)
        );
    } else {
        rec2020 = float3(
            dot(u.camToRec2020Row0.xyz, linearRGB),
            dot(u.camToRec2020Row1.xyz, linearRGB),
            dot(u.camToRec2020Row2.xyz, linearRGB)
        );
    }

    return rec2020 * exp2(u.exposureEV);
}

// ============================================================================
// 3. Built-in Apple Log -> Rec.709 Display LUT & Custom 3D .cube LUT Evaluation
// ============================================================================
inline float linearToSRGBChannel(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    if (v <= 0.0031308f) {
        return 12.92f * v;
    } else {
        return 1.055f * pow(v, 1.0f / 2.4f) - 0.055f;
    }
}

// Smooth cinema soft-knee highlight shoulder above 0.70 so 6+ stops of highlight
// headroom roll off organically like Apple's official Rec.709 display transform.
inline float filmicSoftKnee(float x) {
    float v = max(x, 0.0f);
    const float kneeStart = 0.70f;
    if (v <= kneeStart) {
        return v;
    }
    float excess = v - kneeStart;
    float compressed = (1.0f - kneeStart) * (1.0f - exp(-excess / (1.0f - kneeStart)));
    return kneeStart + compressed;
}

inline float3 applyBuiltInAppleLogToRec709(float3 appleLog) {
    float3 lin2020 = max(decodeAppleLog(appleLog), 0.0f);

    // Rec.2020 -> Rec.709 linear gamut matrix
    float3 lin709 = float3(
        dot(float3( 1.660491f, -0.587641f, -0.072850f), lin2020),
        dot(float3(-0.124550f,  1.132900f, -0.008349f), lin2020),
        dot(float3(-0.018151f, -0.100579f,  1.118730f), lin2020)
    );

    // Gentle highlight desaturation + filmic knee roll-off
    float luma = dot(lin709, float3(0.2126f, 0.7152f, 0.0722f));
    float rolledLuma = filmicSoftKnee(luma);
    float scale = (luma > 1e-5f) ? (rolledLuma / luma) : 1.0f;
    float3 kneeRGB = lin709 * scale;
    float desat = smoothstep(0.75f, 3.5f, luma) * 0.45f;
    kneeRGB = mix(kneeRGB, float3(rolledLuma), desat);

    return float3(
        linearToSRGBChannel(kneeRGB.r),
        linearToSRGBChannel(kneeRGB.g),
        linearToSRGBChannel(kneeRGB.b)
    );
}

inline float3 evaluateLUT(
    float3 appleLog,
    texture3d<half, access::sample> customLUT,
    constant LogPipelineUniforms &u
) {
    if (u.previewLUTMode == 0 || u.lutIntensity <= 0.001f) {
        return appleLog;
    }

    float3 graded;
    if (u.previewLUTMode == 1) {
        graded = applyBuiltInAppleLogToRec709(appleLog);
    } else {
        constexpr sampler lutSampler(
            coord::normalized,
            address::clamp_to_edge,
            mag_filter::linear,
            min_filter::linear
        );
        float3 span = max(u.lutDomainMax.xyz - u.lutDomainMin.xyz, float3(1e-5f));
        float3 uvw = clamp((appleLog - u.lutDomainMin.xyz) / span, 0.0f, 1.0f);

        // Offset by half a texel so 0.0 and 1.0 sample exact corner lattice centers
        float dim = float(max(customLUT.get_width(), 2u));
        float3 texCoord = (uvw * (dim - 1.0f) + 0.5f) / dim;
        graded = float3(customLUT.sample(lutSampler, texCoord).rgb);
    }

    return clamp(mix(appleLog, graded, clamp(u.lutIntensity, 0.0f, 1.0f)), 0.0f, 1.0f);
}

// ============================================================================
// 4. YCbCr Unpacking & 10-bit 'x420' Rec.2020 Packing
// ============================================================================
inline float3 ycbcrToNonLinearRGB(float rawY, float2 rawCbCr, constant LogPipelineUniforms &u) {
    float yNorm, cbNorm, crNorm;

    if (u.is8BitInput == 1) {
        if (u.isFullRangeYCbCr == 1) {
            yNorm  = rawY;
            cbNorm = rawCbCr.x - (128.0f / 255.0f);
            crNorm = rawCbCr.y - (128.0f / 255.0f);
        } else {
            yNorm  = (rawY * 255.0f - 16.0f) / 219.0f;
            cbNorm = (rawCbCr.x * 255.0f - 128.0f) / 224.0f;
            crNorm = (rawCbCr.y * 255.0f - 128.0f) / 224.0f;
        }
    } else {
        // 'x420' packs 10-bit integers in the upper 10 bits (multiplied by 64) of 16-bit unorm
        float y10  = (rawY * 65535.0f) / 64.0f;
        float cb10 = (rawCbCr.x * 65535.0f) / 64.0f;
        float cr10 = (rawCbCr.y * 65535.0f) / 64.0f;

        if (u.isFullRangeYCbCr == 1) {
            yNorm  = y10 / 1023.0f;
            cbNorm = (cb10 - 512.0f) / 1023.0f;
            crNorm = (cr10 - 512.0f) / 1023.0f;
        } else {
            yNorm  = (y10 - 64.0f) / 876.0f;
            cbNorm = (cb10 - 512.0f) / 896.0f;
            crNorm = (cr10 - 512.0f) / 896.0f;
        }
    }

    float3 rgb;
    if (u.inputColorGamut == 0) {
        // ITU-R BT.2020 NCL YCbCr -> R'G'B'
        rgb.r = yNorm + 1.4746f * crNorm;
        rgb.g = yNorm - 0.16455312684366f * cbNorm - 0.57135312684366f * crNorm;
        rgb.b = yNorm + 1.8814f * cbNorm;
    } else {
        // ITU-R BT.709 YCbCr -> R'G'B'
        rgb.r = yNorm + 1.5748f * crNorm;
        rgb.g = yNorm - 0.187324f * cbNorm - 0.468124f * crNorm;
        rgb.b = yNorm + 1.8556f * cbNorm;
    }
    return max(rgb, 0.0f);
}

// Convert R'G'B' (Apple Log in Rec.2020) -> 10-bit Video-Range 'x420' MSB-packed unorm16
inline float3 rgbToRec2020X420Unorm(float3 rgb) {
    // ITU-R BT.2020 NCL R'G'B' -> Y'CbCr
    float y  = 0.2627f * rgb.r + 0.6780f * rgb.g + 0.0593f * rgb.b;
    float cb = (rgb.b - y) / 1.8814f;
    float cr = (rgb.r - y) / 1.4746f;

    float y10  = clamp(rint(64.0f  + 876.0f * y),  64.0f, 940.0f);
    float cb10 = clamp(rint(512.0f + 896.0f * cb), 64.0f, 960.0f);
    float cr10 = clamp(rint(512.0f + 896.0f * cr), 64.0f, 960.0f);

    // Shift into upper 10 bits of 16-bit container (* 64.0 / 65535.0)
    const float kPackScale = 64.0f / 65535.0f;
    return float3(y10 * kPackScale, cb10 * kPackScale, cr10 * kPackScale);
}

// ============================================================================
// Kernel A: 10-bit / 8-bit YCbCr Stream -> Dual-Path Apple Log + Live LUT
// Each thread processes a 2x2 pixel quad for zero-race 4:2:0 output packing.
// ============================================================================
kernel void processYCbCrToAppleLog(
    texture2d<float, access::read>   inLuma         [[texture(0)]],
    texture2d<float, access::sample> inChroma       [[texture(1)]],
    texture2d<float, access::write>  outRecLuma     [[texture(2)]],
    texture2d<float, access::write>  outRecChroma   [[texture(3)]],
    texture2d<half,  access::write>  outPreviewRGBA [[texture(4)]],
    texture3d<half,  access::sample> customLUT      [[texture(5)]],
    constant LogPipelineUniforms    &u              [[buffer(0)]],
    uint2 quadGID [[thread_position_in_grid]]
) {
    uint width  = outRecLuma.get_width();
    uint height = outRecLuma.get_height();
    uint baseX  = quadGID.x * 2u;
    uint baseY  = quadGID.y * 2u;

    if (baseX >= width || baseY >= height) {
        return;
    }

    constexpr sampler chromaSampler(
        coord::normalized,
        address::clamp_to_edge,
        mag_filter::linear,
        min_filter::linear
    );

    float2 invSize = 1.0f / float2(float(width), float(height));
    float2 cbcrAccum = float2(0.0f);
    float sampleCount = 0.0f;

    for (uint dy = 0u; dy < 2u; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint px = baseX + dx;
            uint py = baseY + dy;
            if (px >= width || py >= height) {
                continue;
            }

            uint2 coord = uint2(px, py);
            float rawY = inLuma.read(coord).r;
            float2 uv = (float2(float(px) + 0.5f, float(py) + 0.5f)) * invSize;
            float2 rawCbCr = inChroma.sample(chromaSampler, uv).rg;

            float3 nonLinear = ycbcrToNonLinearRGB(rawY, rawCbCr, u);
            float3 sceneLin2020 = toSceneLinearRec2020(nonLinear, u);
            float3 appleLog = encodeAppleLog(sceneLin2020);

            float3 previewRGB = evaluateLUT(appleLog, customLUT, u);
            outPreviewRGBA.write(half4(half3(previewRGB), 1.0h), coord);

            float3 recordRGB = (u.bakeLUTIntoRecording == 1u) ? previewRGB : appleLog;
            float3 packedYCbCr = rgbToRec2020X420Unorm(recordRGB);

            outRecLuma.write(float4(packedYCbCr.x, 0.0f, 0.0f, 1.0f), coord);
            cbcrAccum += packedYCbCr.yz;
            sampleCount += 1.0f;
        }
    }

    if (sampleCount > 0.0f) {
        float2 avgCbCr = cbcrAccum / sampleCount;
        outRecChroma.write(float4(avgCbCr.x, avgCbCr.y, 0.0f, 1.0f), quadGID);
    }
}

// ============================================================================
// Kernel B: 14-bit Bayer RAW -> 5x5 Malvar-He-Cutler Demosaic -> Apple Log
// Zero-ISP sharpening, full Open Gate 4:3 sensor readout.
// ============================================================================
inline float readNormalizedBayer(
    texture2d<uint, access::read> bayerTex,
    int x,
    int y,
    int maxW,
    int maxH,
    float blackLevel,
    float invRange
) {
    // Mirror-reflect coordinates by 2 pixels at borders to preserve CFA phase parity!
    if (x < 0) x = -x;
    if (y < 0) y = -y;
    if (x >= maxW) x = 2 * maxW - 2 - x;
    if (y >= maxH) y = 2 * maxH - 2 - y;
    x = clamp(x, 0, maxW - 1);
    y = clamp(y, 0, maxH - 1);

    float rawVal = float(bayerTex.read(uint2(x, y)).r);
    return (rawVal - blackLevel) * invRange;
}

// Returns CFA site index: 0 = R, 1 = Gr (G on R row), 2 = Gb (G on B row), 3 = B
inline uint cfaSiteType(uint x, uint y, uint pattern) {
    uint parity = ((y & 1u) << 1u) | (x & 1u); // 0=(0,0), 1=(1,0), 2=(0,1), 3=(1,1)
    if (pattern == 0u) {        // RGGB
        return parity;
    } else if (pattern == 1u) { // BGGR
        const uint mapBGGR[4] = { 3u, 2u, 1u, 0u };
        return mapBGGR[parity];
    } else if (pattern == 2u) { // GRBG
        const uint mapGRBG[4] = { 1u, 0u, 3u, 2u };
        return mapGRBG[parity];
    } else {                    // GBRG
        const uint mapGBRG[4] = { 2u, 3u, 0u, 1u };
        return mapGBRG[parity];
    }
}

inline float3 demosaicMalvar5x5(
    texture2d<uint, access::read> bayerTex,
    int x,
    int y,
    int w,
    int h,
    constant LogPipelineUniforms &u
) {
    float invRange = 1.0f / max(u.rawWhiteLevel - u.rawBlackLevel, 1.0f);
    float bl = u.rawBlackLevel;

    float C  = readNormalizedBayer(bayerTex, x,     y,     w, h, bl, invRange);
    float N  = readNormalizedBayer(bayerTex, x,     y - 1, w, h, bl, invRange);
    float S  = readNormalizedBayer(bayerTex, x,     y + 1, w, h, bl, invRange);
    float W  = readNormalizedBayer(bayerTex, x - 1, y,     w, h, bl, invRange);
    float E  = readNormalizedBayer(bayerTex, x + 1, y,     w, h, bl, invRange);

    float NN = readNormalizedBayer(bayerTex, x,     y - 2, w, h, bl, invRange);
    float SS = readNormalizedBayer(bayerTex, x,     y + 2, w, h, bl, invRange);
    float WW = readNormalizedBayer(bayerTex, x - 2, y,     w, h, bl, invRange);
    float EE = readNormalizedBayer(bayerTex, x + 2, y,     w, h, bl, invRange);

    float NW = readNormalizedBayer(bayerTex, x - 1, y - 1, w, h, bl, invRange);
    float NE = readNormalizedBayer(bayerTex, x + 1, y - 1, w, h, bl, invRange);
    float SW = readNormalizedBayer(bayerTex, x - 1, y + 1, w, h, bl, invRange);
    float SE = readNormalizedBayer(bayerTex, x + 1, y + 1, w, h, bl, invRange);

    uint site = cfaSiteType(uint(x), uint(y), u.bayerPattern);
    float R, G, B;

    if (site == 0u) {
        // Center is Red
        R = C;
        G = (4.0f * C + 2.0f * (N + S + E + W) - (NN + SS + EE + WW)) * 0.125f;
        B = (6.0f * C + 2.0f * (NW + NE + SW + SE) - 1.5f * (NN + SS + EE + WW)) * 0.125f;
    } else if (site == 3u) {
        // Center is Blue
        B = C;
        G = (4.0f * C + 2.0f * (N + S + E + W) - (NN + SS + EE + WW)) * 0.125f;
        R = (6.0f * C + 2.0f * (NW + NE + SW + SE) - 1.5f * (NN + SS + EE + WW)) * 0.125f;
    } else if (site == 1u) {
        // Center is Gr (Green on Red row: E/W are Red, N/S are Blue)
        G = C;
        R = (5.0f * C + 4.0f * (E + W) - (EE + WW) - (NW + NE + SW + SE) + 0.5f * (NN + SS)) * 0.125f;
        B = (5.0f * C + 4.0f * (N + S) - (NN + SS) - (NW + NE + SW + SE) + 0.5f * (EE + WW)) * 0.125f;
    } else {
        // Center is Gb (Green on Blue row: E/W are Blue, N/S are Red)
        G = C;
        B = (5.0f * C + 4.0f * (E + W) - (EE + WW) - (NW + NE + SW + SE) + 0.5f * (NN + SS)) * 0.125f;
        R = (5.0f * C + 4.0f * (N + S) - (NN + SS) - (NW + NE + SW + SE) + 0.5f * (EE + WW)) * 0.125f;
    }

    // Apply As-Shot / Manual White Balance gains & Camera -> Linear Rec.2020 matrix
    // Note: Keep slightly negative noise floor values intact because Apple Log's
    // parabolic shadow segment [R_0 = -0.0564, R_t = 0.01] specifically preserves them!
    float3 camLinear = float3(R, G, B) * u.whiteBalanceGains.xyz;
    float3 rec2020 = float3(
        dot(u.camToRec2020Row0.xyz, camLinear),
        dot(u.camToRec2020Row1.xyz, camLinear),
        dot(u.camToRec2020Row2.xyz, camLinear)
    );
    return rec2020 * exp2(u.exposureEV);
}

kernel void processBayerRAWToAppleLog(
    texture2d<uint,  access::read>   inBayer        [[texture(0)]],
    texture2d<float, access::write>  outRecLuma     [[texture(1)]],
    texture2d<float, access::write>  outRecChroma   [[texture(2)]],
    texture2d<half,  access::write>  outPreviewRGBA [[texture(3)]],
    texture3d<half,  access::sample> customLUT      [[texture(4)]],
    constant LogPipelineUniforms    &u              [[buffer(0)]],
    uint2 quadGID [[thread_position_in_grid]]
) {
    uint width  = outRecLuma.get_width();
    uint height = outRecLuma.get_height();
    uint baseX  = quadGID.x * 2u;
    uint baseY  = quadGID.y * 2u;

    if (baseX >= width || baseY >= height) {
        return;
    }

    int inW = int(inBayer.get_width());
    int inH = int(inBayer.get_height());

    // Center-crop offset if output dimensions are even-aligned slightly smaller than full Bayer dimensions
    int offsetX = max((inW - int(width)) / 2, 0) & ~1;
    int offsetY = max((inH - int(height)) / 2, 0) & ~1;

    float2 cbcrAccum = float2(0.0f);
    float sampleCount = 0.0f;

    for (uint dy = 0u; dy < 2u; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint px = baseX + dx;
            uint py = baseY + dy;
            if (px >= width || py >= height) {
                continue;
            }

            uint2 outCoord = uint2(px, py);
            float3 sceneLin2020 = demosaicMalvar5x5(inBayer, int(px) + offsetX, int(py) + offsetY, inW, inH, u);
            float3 appleLog = encodeAppleLog(sceneLin2020);

            float3 previewRGB = evaluateLUT(appleLog, customLUT, u);
            outPreviewRGBA.write(half4(half3(previewRGB), 1.0h), outCoord);

            float3 recordRGB = (u.bakeLUTIntoRecording == 1u) ? previewRGB : appleLog;
            float3 packedYCbCr = rgbToRec2020X420Unorm(recordRGB);

            outRecLuma.write(float4(packedYCbCr.x, 0.0f, 0.0f, 1.0f), outCoord);
            cbcrAccum += packedYCbCr.yz;
            sampleCount += 1.0f;
        }
    }

    if (sampleCount > 0.0f) {
        float2 avgCbCr = cbcrAccum / sampleCount;
        outRecChroma.write(float4(avgCbCr.x, avgCbCr.y, 0.0f, 1.0f), quadGID);
    }
}

// ============================================================================
// 5. Live Viewfinder Render Pipeline (Aspect-Fit + Orientation + Frame Guides)
// ============================================================================
struct ViewfinderVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct ViewfinderUniforms {
    float2 scale;          // Aspect-fit XY scale
    uint rotationMode;     // 0 = 0 deg, 1 = 90 deg CW, 2 = 180 deg, 3 = 270 deg CW
    uint showFrameGuide;   // 0 = None, 1 = 16:9 guide, 2 = 2.39:1 Anamorphic scope guide
};

vertex ViewfinderVertexOut viewfinderVertex(
    uint vertexID [[vertex_id]],
    constant ViewfinderUniforms &vu [[buffer(0)]]
) {
    // Fullscreen triangle strip: (-1,-1), (1,-1), (-1,1), (1,1)
    const float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    const float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    float2 uv = uvs[vertexID];
    float2 rotatedUV = uv;
    if (vu.rotationMode == 1u) {
        rotatedUV = float2(uv.y, 1.0f - uv.x);
    } else if (vu.rotationMode == 2u) {
        rotatedUV = float2(1.0f - uv.x, 1.0f - uv.y);
    } else if (vu.rotationMode == 3u) {
        rotatedUV = float2(1.0f - uv.y, uv.x);
    }

    ViewfinderVertexOut out;
    out.position = float4(positions[vertexID] * vu.scale, 0.0f, 1.0f);
    out.texCoord = rotatedUV;
    return out;
}

fragment half4 viewfinderFragment(
    ViewfinderVertexOut in [[stage_in]],
    texture2d<half, access::sample> previewTex [[texture(0)]],
    constant ViewfinderUniforms &vu [[buffer(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, mag_filter::linear, min_filter::linear);
    half4 color = previewTex.sample(s, in.texCoord);

    // Optional Open Gate cinema crop guide overlay (subtle dimmed letterbox + thin line)
    if (vu.showFrameGuide > 0u) {
        bool rotated90 = (vu.rotationMode == 1u || vu.rotationMode == 3u);
        float texW = rotated90 ? float(previewTex.get_height()) : float(previewTex.get_width());
        float texH = rotated90 ? float(previewTex.get_width())  : float(previewTex.get_height());
        float currentAspect = texW / max(texH, 1.0f);
        float targetAspect = (vu.showFrameGuide == 1u) ? (16.0f / 9.0f) : 2.39f;

        if (currentAspect < targetAspect) {
            // Letterbox top/bottom
            float visibleFraction = currentAspect / targetAspect;
            float margin = 0.5f * (1.0f - visibleFraction);
            float vCoord = rotated90 ? in.texCoord.x : in.texCoord.y;
            float dist = min(abs(vCoord - margin), abs(vCoord - (1.0f - margin)));
            if (dist < 0.0018f) {
                return half4(1.0h, 0.82h, 0.2h, 0.85h);
            } else if (vCoord < margin || vCoord > (1.0f - margin)) {
                color.rgb *= 0.38h;
            }
        }
    }

    return color;
}
