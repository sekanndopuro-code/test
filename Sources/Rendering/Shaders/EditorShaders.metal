#include <metal_stdlib>
using namespace metal;

// MARK: - 共通頂点・ユニフォーム構造体 (Swift 側とバイト配置を厳密一致)

struct SolidVertex {
    packed_float2 pos;
    uchar4 color;
};

struct TexturedVertex {
    packed_float2 pos;
    packed_float2 uv;
    uchar4 tint;
};

struct MatrixUniform {
    float4x4 matrix;
};

/// スペクトログラム描画ユニフォーム (32 bytes)
struct SpectrogramUniforms {
    float opacity;
    float contrast;
    float strength;
    float threshold;
    uint  mode;      // 0: standard, 1: melody, 2: edge2D
    float pad0;
    float pad1;
    float pad2;
};

/// Beat 空間 GPU スライドリボン頂点 (20 bytes)
/// 大きな拍番号・高ズーム (1/32 拍) でも Float32 桁落ちゼロにするため整数部と小数部を分離。
struct BeatRibbonVertex {
    float  xNorm;
    float  halfW;
    int    beatInt;
    float  beatFrac;
    uchar4 color;
};

/// タップ / ウィップ Instanced 描画データ (20 bytes)
/// flags:
///   bit 0 (1): selected (赤色)
///   bit 1 (2): screenY mode (beatFrac に直接 screen yMid を格納 — FX 表示用)
///   bit 2 (4): draft ghost (alpha 0.8)
struct NoteInstance {
    float xNorm;
    float wNorm;
    int   beatInt;
    float beatFrac;
    uint  flags;
};

/// エディタレーン共通ユニフォーム (48 bytes)
struct EditorUniforms {
    float2 viewportSize;
    float  trackL;
    float  trackW;
    float  playY;
    float  ppb;
    int    viewBeatInt;
    float  viewBeatFrac;
    float  noteScale;
    float  barLift;
    float  spillL;
    float  pixelScale;
};

// MARK: - 1. 頂点色 2D/3D ソリッドパイプライン

struct SolidOut {
    float4 position [[position]];
    float4 color;
};

vertex SolidOut solidVertex(
    const device SolidVertex* verts [[buffer(0)]],
    constant MatrixUniform& u       [[buffer(1)]],
    uint vid                        [[vertex_id]]
) {
    SolidVertex v = verts[vid];
    SolidOut out;
    out.position = u.matrix * float4(v.pos[0], v.pos[1], 0.0, 1.0);
    out.color = float4(v.color) * (1.0 / 255.0);
    return out;
}

fragment float4 solidFragment(SolidOut in [[stage_in]]) {
    return in.color;
}

// MARK: - 2. Beat 空間 GPU リボンパイプライン

vertex SolidOut beatRibbonVertex(
    const device BeatRibbonVertex* verts [[buffer(0)]],
    constant EditorUniforms& u           [[buffer(1)]],
    uint vid                             [[vertex_id]]
) {
    BeatRibbonVertex v = verts[vid];
    float db = float(v.beatInt - u.viewBeatInt) + (v.beatFrac - u.viewBeatFrac);
    float screenX = u.spillL + u.trackL + ((v.xNorm + v.halfW) / 255.0) * u.trackW;
    float screenY = u.playY - db * u.ppb;
    float2 ndc = float2(
        (screenX / u.viewportSize.x) * 2.0 - 1.0,
        1.0 - (screenY / u.viewportSize.y) * 2.0
    );
    SolidOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.color = float4(v.color) * (1.0 / 255.0);
    return out;
}

// MARK: - 3. タップノーツ Instanced SDF パイプライン

constant float2 kQuadCorners[6] = {
    float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
    float2( 1.0, -1.0), float2( 1.0,  1.0), float2(-1.0,  1.0)
};

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float sdSegment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float denom = dot(ba, ba);
    float h = denom > 1e-6 ? clamp(dot(pa, ba) / denom, 0.0, 1.0) : 0.0;
    return length(pa - ba * h);
}

struct TapOut {
    float4 position [[position]];
    float2 localPos;
    float2 halfSize;
    float  pixelScale;
    uint   flags;
};

vertex TapOut tapInstanceVertex(
    const device NoteInstance* instances [[buffer(0)]],
    constant EditorUniforms& u           [[buffer(1)]],
    uint vid                             [[vertex_id]],
    uint iid                             [[instance_id]]
) {
    NoteInstance inst = instances[iid];
    TapOut out;
    if ((inst.flags & 8u) != 0u) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.halfSize = float2(0.0);
        out.pixelScale = u.pixelScale;
        out.flags = inst.flags;
        return out;
    }
    float tapHalfH0 = 11.5 * 0.5;
    float tapHalfH = tapHalfH0 * u.noteScale;
    float yMid;
    if ((inst.flags & 2u) != 0u) {
        yMid = inst.beatFrac;
    } else {
        float db = float(inst.beatInt - u.viewBeatInt) + (inst.beatFrac - u.viewBeatFrac);
        float lineY = u.playY - db * u.ppb;
        yMid = lineY - u.barLift - tapHalfH0 * (u.noteScale - 1.0);
    }

    float hw = max(1.0, (inst.wNorm / 255.0) * u.trackW * 0.5);
    if (yMid < -(tapHalfH + 16.0) || yMid > u.viewportSize.y + (tapHalfH + 16.0)) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.halfSize = float2(hw, tapHalfH);
        out.pixelScale = u.pixelScale;
        out.flags = inst.flags;
        return out;
    }

    float cx = u.spillL + u.trackL + (inst.xNorm / 255.0) * u.trackW;
    float2 halfSize = float2(hw, tapHalfH);
    float pad = 3.5;
    float2 localPos = kQuadCorners[vid] * (halfSize + pad);
    float2 screenPos = float2(cx, yMid) + localPos;
    float2 ndc = float2(
        (screenPos.x / u.viewportSize.x) * 2.0 - 1.0,
        1.0 - (screenPos.y / u.viewportSize.y) * 2.0
    );

    out.position = float4(ndc, 0.0, 1.0);
    out.localPos = localPos;
    out.halfSize = halfSize;
    out.pixelScale = u.pixelScale;
    out.flags = inst.flags;
    return out;
}

fragment float4 tapInstanceFragment(TapOut in [[stage_in]]) {
    bool sel = (in.flags & 1u) != 0u;
    float alphaMul = (in.flags & 16u) != 0u ? 0.28 : ((in.flags & 4u) != 0u ? 0.8 : 1.0);

    float3 outerCol = sel ? float3(1.000, 0.660, 0.660) : float3(0.643, 0.910, 1.000);
    float3 midCol   = sel ? float3(0.620, 0.100, 0.120) : float3(0.016, 0.443, 0.635);
    float3 coreCol  = sel ? float3(1.000, 0.820, 0.820) : float3(0.816, 0.996, 1.000);
    float3 glowCol  = sel ? float3(1.000, 0.300, 0.300) : float3(0.250, 0.800, 1.000);

    float2 p = in.localPos;
    float2 b = in.halfSize;
    float aa = max(0.35, in.pixelScale * 0.75);

    float rOuter = min(3.2, min(b.x, b.y));
    float dOuter = sdRoundedBox(p, b, rOuter);

    float glowMask = smoothstep(aa, -aa, dOuter - 2.0);
    float glowA = 0.22 * glowMask;

    float bodyMask = smoothstep(aa, -aa, dOuter);
    float3 bodyRGB = outerCol;
    if (b.x > 4.0) {
        float2 bMid = max(b - 1.5, float2(0.1));
        float dMid = sdRoundedBox(p, bMid, min(1.8, min(bMid.x, bMid.y)));
        bodyRGB = mix(bodyRGB, midCol, smoothstep(aa, -aa, dMid));

        float2 bCore = max(b - 3.0, float2(0.1));
        float dCore = sdRoundedBox(p, bCore, min(0.8, min(bCore.x, bCore.y)));
        bodyRGB = mix(bodyRGB, coreCol, smoothstep(aa, -aa, dCore));
    }

    float outA = bodyMask + glowA * (1.0 - bodyMask);
    if (outA <= 0.001) { discard_fragment(); }
    float3 outRGB = (bodyRGB * bodyMask + glowCol * glowA * (1.0 - bodyMask)) / outA;
    return float4(outRGB, outA * alphaMul);
}

// MARK: - 4. ウィップノーツ Instanced SDF パイプライン

struct WipeOut {
    float4 position [[position]];
    float2 localPos;
    float2 halfSize; // (hw, h = 6.0 * noteScale)
    float  noteScale;
    float  pixelScale;
    uint   flags;
};

vertex WipeOut wipeInstanceVertex(
    const device NoteInstance* instances [[buffer(0)]],
    constant EditorUniforms& u           [[buffer(1)]],
    uint vid                             [[vertex_id]],
    uint iid                             [[instance_id]]
) {
    NoteInstance inst = instances[iid];
    WipeOut out;
    if ((inst.flags & 8u) != 0u) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.halfSize = float2(0.0);
        out.noteScale = u.noteScale;
        out.pixelScale = u.pixelScale;
        out.flags = inst.flags;
        return out;
    }
    float wipeHalfH0 = 6.0;
    float h = wipeHalfH0 * u.noteScale;
    float yMid;
    if ((inst.flags & 2u) != 0u) {
        yMid = inst.beatFrac;
    } else {
        float db = float(inst.beatInt - u.viewBeatInt) + (inst.beatFrac - u.viewBeatFrac);
        float lineY = u.playY - db * u.ppb;
        yMid = lineY - u.barLift - wipeHalfH0 * (u.noteScale - 1.0);
    }

    float hw = max(1.0, (inst.wNorm / 255.0) * u.trackW * 0.5);
    if (yMid < -(h + 16.0) || yMid > u.viewportSize.y + (h + 16.0)) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.halfSize = float2(hw, h);
        out.noteScale = u.noteScale;
        out.pixelScale = u.pixelScale;
        out.flags = inst.flags;
        return out;
    }

    float cx = u.spillL + u.trackL + (inst.xNorm / 255.0) * u.trackW;
    float2 halfSize = float2(hw, h);
    float pad = 4.0;
    float2 localPos = kQuadCorners[vid] * (halfSize + pad);
    float2 screenPos = float2(cx, yMid) + localPos;
    float2 ndc = float2(
        (screenPos.x / u.viewportSize.x) * 2.0 - 1.0,
        1.0 - (screenPos.y / u.viewportSize.y) * 2.0
    );

    out.position = float4(ndc, 0.0, 1.0);
    out.localPos = localPos;
    out.halfSize = halfSize;
    out.noteScale = u.noteScale;
    out.pixelScale = u.pixelScale;
    out.flags = inst.flags;
    return out;
}

fragment float4 wipeInstanceFragment(WipeOut in [[stage_in]]) {
    bool sel = (in.flags & 1u) != 0u;
    float alphaMul = (in.flags & 16u) != 0u ? 0.28 : ((in.flags & 4u) != 0u ? 0.8 : 1.0);

    float3 outerCol = sel ? float3(1.000, 0.360, 0.360) : float3(0.969, 0.992, 0.290);
    float3 midCol   = sel ? float3(0.580, 0.250, 0.250) : float3(0.580, 0.588, 0.290);
    float3 coreCol  = sel ? float3(1.000, 0.800, 0.800) : float3(1.000, 0.988, 0.773);
    float3 glowCol  = sel ? float3(1.000, 0.300, 0.300) : float3(0.950, 0.950, 0.250);

    float2 p = in.localPos;
    float hw = in.halfSize.x;
    float h  = in.halfSize.y;
    float aa = max(0.35, in.pixelScale * 0.75);

    float bodyW = hw * 2.0 - 8.0;
    if (bodyW < 6.0) {
        float2 b = float2(max(1.0, hw), h);
        float d = sdRoundedBox(p, b, min(2.0, min(b.x, b.y)));
        float m = smoothstep(aa, -aa, d);
        if (m <= 0.001) { discard_fragment(); }
        return float4(outerCol, m * alphaMul);
    }

    float hexHW = bodyW * 0.5;
    float t = min(3.4, hexHW - 1.5);
    float2 q = abs(p);
    float2 n = normalize(float2(h, t));
    float dHex = max(q.y - h, dot(q - float2(hexHW, 0.0), n));

    float glowA = 0.22 * smoothstep(aa, -aa, dHex - 2.0);
    float bodyMask = smoothstep(aa, -aa, dHex);
    float3 bodyRGB = outerCol;
    bodyRGB = mix(bodyRGB, midCol, smoothstep(aa, -aa, dHex + 2.0));
    bodyRGB = mix(bodyRGB, coreCol, smoothstep(aa, -aa, dHex + 3.5));

    float outA = bodyMask + glowA * (1.0 - bodyMask);
    float3 outRGB = outA > 1e-4 ? (bodyRGB * bodyMask + glowCol * glowA * (1.0 - bodyMask)) / outA : outerCol;

    // 外側の「<」「>」矢印 (太さ 1.6pt)
    float arrowH = 4.5 * in.noteScale;
    float dArrow = sdSegment(q, float2(hw - 3.2, arrowH), float2(hw - 0.8, 0.0)) - 0.8;
    float arrMask = smoothstep(aa, -aa, dArrow);
    if (arrMask > 0.001) {
        float nextA = arrMask + outA * (1.0 - arrMask);
        outRGB = (outerCol * arrMask + outRGB * outA * (1.0 - arrMask)) / max(nextA, 1e-4);
        outA = nextA;
    }

    if (outA <= 0.001) { discard_fragment(); }
    return float4(outRGB, outA * alphaMul);
}

// MARK: - 5/6/7. テクスチャ付き 2D/3D パイプライン (通常 α / 乗算済み α / Screen Blend)

struct TexturedOut {
    float4 position [[position]];
    float2 uv;
    float4 tint;
};

vertex TexturedOut texturedVertex(
    const device TexturedVertex* verts [[buffer(0)]],
    constant MatrixUniform& u          [[buffer(1)]],
    uint vid                           [[vertex_id]]
) {
    TexturedVertex v = verts[vid];
    TexturedOut out;
    out.position = u.matrix * float4(v.pos[0], v.pos[1], 0.0, 1.0);
    out.uv = float2(v.uv[0], v.uv[1]);
    out.tint = float4(v.tint) * (1.0 / 255.0);
    return out;
}

fragment float4 texturedAlphaFragment(
    TexturedOut in             [[stage_in]],
    texture2d<float> tex       [[texture(0)]],
    sampler samp               [[sampler(0)]]
) {
    return tex.sample(samp, in.uv) * in.tint;
}

fragment float4 texturedPremulFragment(
    TexturedOut in             [[stage_in]],
    texture2d<float> tex       [[texture(0)]],
    sampler samp               [[sampler(0)]]
) {
    float4 s = tex.sample(samp, in.uv);
    return float4(s.rgb * in.tint.rgb * in.tint.a, s.a * in.tint.a);
}

// MARK: - 8. スペクトログラム RG8Unorm + 1D カラー LUT リアルタイム調整パイプライン

static inline float applySCurveContrast(float x, float c) {
    if (x <= 0.0 || x >= 1.0 || fabs(c - 1.0) < 1e-4) {
        return x;
    }
    if (x < 0.5) {
        return 0.5 * pow(2.0 * x, c);
    } else {
        return 1.0 - 0.5 * pow(2.0 * (1.0 - x), c);
    }
}

fragment float4 spectrogramFragment(
    TexturedOut in                  [[stage_in]],
    texture2d<float> specTex        [[texture(0)]],
    texture2d<float> lutTex         [[texture(1)]],
    sampler samp                    [[sampler(0)]],
    constant SpectrogramUniforms& u [[buffer(0)]]
) {
    float2 rg = specTex.sample(samp, in.uv).rg;
    float val = (u.mode == 0u) ? rg.r : mix(rg.r, rg.g, clamp(u.strength, 0.0, 1.0));
    float th = clamp(u.threshold, 0.0, 0.92);
    val = clamp((val - th) / max(1.0 - th, 1e-4), 0.0, 1.0);
    val = applySCurveContrast(val, max(u.contrast, 0.1));
    float4 lutCol = lutTex.sample(samp, float2(val, 0.5));
    float op = clamp(u.opacity, 0.0, 1.0);
    return float4(lutCol.rgb * op, lutCol.a * op);
}
