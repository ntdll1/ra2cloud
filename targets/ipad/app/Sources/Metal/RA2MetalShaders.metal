#include <metal_stdlib>
using namespace metal;

struct RA2ViewportUniforms {
    float4 fitRect;   // (x, y, w, h) normalized [0..1] aspect-fit box inside MTKView
    float4 zoomPan;   // (zoom, panX, panY, 0)
};

struct VertexOut {
    float4 position [[position]];
    float2 viewUV;
};

vertex VertexOut ra2FullscreenVertex(uint vid [[vertex_id]]) {
    const float2 pos[4] = {
        float2(-1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0,  1.0),
        float2( 1.0, -1.0)
    };
    const float2 uv[4] = {
        float2(0.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0)
    };

    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    out.viewUV   = uv[vid];
    return out;
}

fragment float4 ra2FramebufferFragment(
    VertexOut in [[stage_in]],
    texture2d<float> gameTex [[texture(0)]],
    constant RA2ViewportUniforms &u [[buffer(0)]]) {

    float nx = (in.viewUV.x - u.fitRect.x) / max(u.fitRect.z, 1e-5);
    float ny = (in.viewUV.y - u.fitRect.y) / max(u.fitRect.w, 1e-5);

    if (nx < 0.0 || nx > 1.0 || ny < 0.0 || ny > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    float zoom = max(u.zoomPan.x, 1.0);
    float2 gameUV;
    gameUV.x = (nx - 0.5) / zoom + 0.5 + u.zoomPan.y;
    gameUV.y = (ny - 0.5) / zoom + 0.5 + u.zoomPan.z;

    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return gameTex.sample(linearSampler, gameUV);
}
