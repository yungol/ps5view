// Shaders Metal compilados en tiempo de ejecución (las Command Line Tools no traen el compilador `metal`).
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

// Triángulo que cubre todo el viewport.
vertex VOut fullscreenVS(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

// YCbCr 4:2:0 (BT.709) -> RGB, en espacio gamma (lo que espera MetalFX en modo perceptual).
fragment float4 yuvToRGB(VOut in [[stage_in]],
                         texture2d<float> yTex [[texture(0)]],
                         texture2d<float> cTex [[texture(1)]],
                         constant int &fullRange [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = yTex.sample(s, in.uv).r;
    float2 c = cTex.sample(s, in.uv).rg;
    if (fullRange == 0) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        c = (c - 128.0 / 255.0) * (255.0 / 224.0);
    } else {
        c = c - 128.0 / 255.0;
    }
    float3 rgb = float3(y + 1.5748 * c.y,
                        y - 0.1873 * c.x - 0.4681 * c.y,
                        y + 1.8556 * c.x);
    return float4(saturate(rgb), 1.0);
}

// Contrast Adaptive Sharpening simplificado.
static float3 casSample(texture2d<float> t, float2 uv, float sharp) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = t.sample(s, uv).rgb;
    if (sharp <= 0.001) return c;
    float2 px = 1.0 / float2(t.get_width(), t.get_height());
    float3 n = t.sample(s, uv + float2(0.0, -px.y)).rgb;
    float3 so = t.sample(s, uv + float2(0.0, px.y)).rgb;
    float3 w = t.sample(s, uv + float2(-px.x, 0.0)).rgb;
    float3 e = t.sample(s, uv + float2(px.x, 0.0)).rgb;
    float3 mn = min(c, min(min(n, so), min(w, e)));
    float3 mx = max(c, max(max(n, so), max(w, e)));
    float3 amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
    float3 wgt = amp * (-1.0 / mix(8.0, 5.0, sharp));
    return saturate((c + (n + so + w + e) * wgt) / (1.0 + 4.0 * wgt));
}

struct PresentParams {
    float sharpness;
    int mode;      // 0 original, 1 mejorado, 2 comparación dividida
    float split;   // posición del corte en modo 2 (0..1)
    float lineWidth; // ancho de la línea divisoria en uv
};

// tex0 = original 1080p, tex1 = salida de MetalFX (o el original si no hay escalado).
fragment float4 present(VOut in [[stage_in]],
                        texture2d<float> tex0 [[texture(0)]],
                        texture2d<float> tex1 [[texture(1)]],
                        constant PresentParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    if (p.mode == 0) return float4(tex0.sample(s, in.uv).rgb, 1.0);
    if (p.mode == 2) {
        if (abs(in.uv.x - p.split) < p.lineWidth) return float4(1.0, 1.0, 1.0, 1.0);
        if (in.uv.x < p.split) return float4(tex0.sample(s, in.uv).rgb, 1.0);
    }
    return float4(casSample(tex1, in.uv, p.sharpness), 1.0);
}
"""
