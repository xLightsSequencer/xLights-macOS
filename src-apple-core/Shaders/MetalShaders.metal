//
//  MetalShaders.metal
//
//  Copyright © 2021 Daniel Kulp. All rights reserved.
//

#include <metal_stdlib>
#include <simd/simd.h>

#include "MetalShaderTypes.h"

using namespace metal;

struct ColorVertexData {
    float4 vert [[position]];
    half4 color;

    int renderType;
    float  pointSize [[point_size]];
    float  pointSmoothMin;
    float  pointSmoothMax;
};

vertex ColorVertexData singleColorVertexShader(const device float3 *vertices  [[buffer(BufferIndexMeshPositions)]],
                                      constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]],
                                      uint vid [[vertex_id]]){
    return {
            frameData.MVP * float4(vertices[vid], 1.0), half4(frameData.fragmentColor),
            frameData.renderType, frameData.pointSize, frameData.pointSmoothMin, frameData.pointSmoothMax
    };
}

vertex ColorVertexData multiColorVertexShader(const device float3 *vertices  [[buffer(BufferIndexMeshPositions)]],
                                              const device uchar4 *colors  [[buffer(BufferIndexMeshColors)]],
                                              constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]],
                                              uint vid [[vertex_id]]){
    half4 color = half4(colors[vid].r, colors[vid].g, colors[vid].b, colors[vid].a);
    color /= 255.0f;
    return {
        frameData.MVP * float4(vertices[vid], 1.0), color,
        frameData.renderType, frameData.pointSize, frameData.pointSmoothMin, frameData.pointSmoothMax
    };
}

struct IndexedColorData {
    float positionx [[attribute(0)]];
    float positiony [[attribute(1)]];
    float positionz [[attribute(2)]];
    uint32_t colorIndex [[attribute(3)]];
};
vertex ColorVertexData indexedColorVertexShader(IndexedColorData vertices [[stage_in]],
                                                const device uchar4 *colors  [[buffer(BufferIndexMeshColors)]],
                                                constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]]){
    uint32_t cidx = vertices.colorIndex;
    half4 color = half4(colors[cidx].r, colors[cidx].g, colors[cidx].b, colors[cidx].a);
    color /= 255.0f;
    return {
        frameData.MVP * float4(vertices.positionx, vertices.positiony, vertices.positionz, 1.0), color,
        frameData.renderType, frameData.pointSize, frameData.pointSmoothMin, frameData.pointSmoothMax
    };
}

fragment half4 colorFragmentShader(ColorVertexData in [[stage_in]],
                                    float2 pointCoord [[point_coord]]){
    return in.color;
}
fragment half4 pointSmoothFragmentShader(ColorVertexData in [[stage_in]],
                                          float2 pointCoord [[point_coord]]){
    float dist = length(pointCoord - float2(0.5));
    half4 out_color = in.color;
    out_color.a *= 1.0 - smoothstep(in.pointSmoothMin, in.pointSmoothMax, dist);
    if (out_color.a == 0) discard_fragment();
    return out_color;
}


struct TextureVertexData {
    float4 vert [[position]];;
    float2 texPosition;
    half4 forceColor;
};
vertex TextureVertexData textureVertexShader(const device float3 *vertices  [[buffer(BufferIndexMeshPositions)]],
                                             const device float2 *tvertices  [[buffer(BufferIndexTexturePositions)]],
                                             constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]],
                                             uint vid [[vertex_id]]){
    TextureVertexData d = { frameData.MVP * float4(vertices[vid], 1.0), tvertices[vid] , half4(frameData.fragmentColor)};
    return d;
}
fragment half4 textureFragmentShader(TextureVertexData in [[stage_in]],
                                      texture2d<half>  texture [[ texture(TextureIndexBase) ]]) {
    constexpr sampler linearSampler(mip_filter::none,
                                    mag_filter::linear,
                                    min_filter::linear);

    half4 sample = texture.sample(linearSampler, in.texPosition);
    half4 out_color = sample * in.forceColor;
    if (out_color.a == 0) discard_fragment();
    return out_color;
}
fragment half4 textureNearestFragmentShader(TextureVertexData in [[stage_in]],
                                             texture2d<half, access::sample>  texture [[ texture(TextureIndexBase) ]]) {
    constexpr sampler nearestSampler(mip_filter::none,
                                    mag_filter::nearest,
                                    min_filter::linear);

    half4 sample = texture.sample(nearestSampler, in.texPosition);
    half4 out_color = sample * in.forceColor;
    if (out_color.a == 0) discard_fragment();
    return out_color;
}
fragment half4 textureColorFragmentShader(TextureVertexData in [[stage_in]],
                                      texture2d<float>  texture [[ texture(TextureIndexBase) ]]) {
    constexpr sampler linearSampler(mip_filter::none,
                                    mag_filter::linear,
                                    min_filter::linear);

    float4 sample = texture.sample(linearSampler, in.texPosition);
    half4 out_color = half4(in.forceColor.rgb, sample.a * in.forceColor.a);
    if (out_color.a == 0) discard_fragment();
    return out_color;
}





// --- procedural programs -----------------------------------------------------
// Keep in step with the GLSL copies in xlOGL3GraphicsContext.cpp and
// src-core/graphics/vulkan/shaders/flame.frag.

static float procHash(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}
static float procNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(procHash(i), procHash(i + float2(1.0, 0.0)), u.x),
               mix(procHash(i + float2(0.0, 1.0)), procHash(i + float2(1.0, 1.0)), u.x), u.y);
}
static float procFbm(float2 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 5; i++) {
        v += a * procNoise(p);
        p = p * 2.03 + float2(1.7, 9.2);
        a *= 0.5;
    }
    return v;
}

// uv.x across the quad, uv.y from the nozzle (0) to the tip (1).
static float4 procFlame(float2 uv, float t, float seed, float intensity, float aspect, float4 tint) {
    float x = (uv.x - 0.5) * 2.0;
    float y = uv.y;
    float2 q = float2(x * 1.2, y * aspect * 0.8);
    float n = procFbm(q * 2.0 + float2(seed * 7.13, -t * 2.6));
    float n2 = procFbm(q * 4.0 + float2(-seed * 3.1, -t * 4.3));
    // Licks sideways, more toward the top.
    x += (n - 0.5) * 0.9 * y;
    // Narrow at the nozzle, widest about a fifth of the way up, tapering to the tip.
    float w = 0.62 * pow(max(1.0 - y, 0.0), 0.55) * (0.15 + 1.05 * smoothstep(0.0, 0.22, y));
    float body = 1.0 - smoothstep(w * 0.45, w + 0.0001, abs(x));
    float tip = 1.0 - smoothstep(0.45, 0.95, y + (n2 - 0.5) * 0.5);
    float heat = body * tip * (0.75 + 0.5 * n2) * intensity;
    float core = (1.0 - smoothstep(0.0, w * 0.5 + 0.001, abs(x))) * (1.0 - smoothstep(0.1, 0.6, y));
    heat = clamp(heat + core * 0.35 * intensity, 0.0, 1.4);
    // Narrow at the nozzle and fading in over its first few percent, so the
    // quad's base edge never shows as a hard cut, whatever the aim.
    heat *= smoothstep(0.0, 0.05, y);
    float3 col = float3(clamp(heat * 1.7, 0.0, 1.0), clamp(heat * heat * 0.85, 0.0, 1.0), clamp(heat * heat * heat * heat * 0.4, 0.0, 1.0));
    // Premultiplied and blended (one, one - alpha). Where it is bright it
    // covers most of what is behind it, so crossing flames keep their shape
    // instead of adding up to white; its alpha never exceeds the light it
    // adds, so the dim rim of one flame can't draw a dark seam over a
    // brighter one behind it.
    float3 e = col * smoothstep(0.04, 0.35, heat);
    return float4(e * tint.rgb * tint.a, 0.8 * max(max(e.r, e.g), e.b) * tint.a);
}

// uv across the quad; the ball is centred. intensity is its heat: 1 when
// released, falling to 0 as it burns out, turning to smoke on the way.
static float4 procFireball(float2 uv, float t, float seed, float intensity, float aspect, float4 tint) {
    float2 p = (uv - 0.5) * 2.0;
    // Churns upward inside as it burns.
    float n = procFbm(p * 1.8 + float2(seed * 5.3, -t * 1.6));
    float n2 = procFbm(p * 3.6 + float2(-seed * 2.7, -t * 2.9));
    float r = length(p + (float2(n, n2) - 0.5) * 0.35);
    // Ragged, billowing edge.
    float edge = 0.7 + (n2 - 0.5) * 0.45;
    float body = 1.0 - smoothstep(edge * 0.55, edge, r);
    float heat = body * (0.55 + 0.7 * n) * intensity;
    heat += (1.0 - smoothstep(0.0, 0.5, r)) * 0.3 * intensity * intensity;
    heat = clamp(heat, 0.0, 1.4);
    float3 fire = float3(clamp(heat * 1.7, 0.0, 1.0), clamp(heat * heat * 1.3, 0.0, 1.0), clamp(heat * heat * heat * heat * 1.1, 0.0, 1.0));
    float smoke = body * 1.1 * intensity * (1.0 - intensity);
    // Premultiplied, like the flame: the fire adds light and partly covers,
    // so a cool rim over a brighter flame doesn't ring the ball. Smoke covers.
    float3 e = fire * smoothstep(0.04, 0.35, heat);
    float sa = smoke * (1.0 - smoothstep(0.04, 0.35, heat));
    float a = clamp(0.5 * max(max(e.r, e.g), e.b) + sa, 0.0, 1.0);
    return float4((e + float3(0.10, 0.09, 0.08) * sa) * tint.rgb * tint.a, a * tint.a);
}

// A soft puff of smoke or vapour (xlProceduralKind::Vapor), coloured by the
// tint. Each puff's texture coordinates carry its own pattern seed and
// density as whole-number offsets (xlPackVaporUV), so one draw holds a cloud.
static float4 procVapor(float2 uv, float t, float seed, float intensity, float4 tint) {
    float2 cell = floor(uv * 0.5);
    float2 lp = uv - 2.0 * cell;
    float s = seed + fract(cell.x * 0.618) * 10.0;
    float dens = cell.y / 255.0 * intensity;
    float2 q = (lp - 0.5) * 2.0;
    // Churns slowly.
    float n = procFbm(q * 1.6 + float2(s * 3.7, s * 1.3 - t * 0.35));
    float n2 = procFbm(q * 3.1 + float2(-s * 2.1 + t * 0.2, s * 4.9));
    float r = length(q + (float2(n, n2) - 0.5) * 0.5);
    float edge = 0.8 + (n - 0.5) * 0.35;
    float body = 1.0 - smoothstep(edge * 0.2, edge, r);
    float a = clamp(body * (0.45 + 0.9 * n2) * dens, 0.0, 1.0) * tint.a;
    // Lit from above: a brighter top, a greyer underside. Premultiplied, and
    // it covers what is behind it.
    float shade = 0.72 + 0.28 * lp.y + 0.15 * (n2 - 0.5);
    return float4(tint.rgb * shade * a, a);
}

fragment half4 vaporFragmentShader(TextureVertexData in [[stage_in]],
                                   constant MTLProceduralData &p [[buffer(FragmentBufferIndexProcedural)]]) {
    float4 c = procVapor(in.texPosition, p.time, p.seed, p.intensity, p.tint);
    if (c.a < 0.004) discard_fragment();
    return half4(c);
}

fragment half4 fireballFragmentShader(TextureVertexData in [[stage_in]],
                                      constant MTLProceduralData &p [[buffer(FragmentBufferIndexProcedural)]]) {
    float4 c = procFireball(in.texPosition, p.time, p.seed, p.intensity, p.aspect, p.tint);
    if (max(max(c.r, c.g), max(c.b, c.a)) < 0.004) discard_fragment();
    return half4(c);
}

fragment half4 flameFragmentShader(TextureVertexData in [[stage_in]],
                                   constant MTLProceduralData &p [[buffer(FragmentBufferIndexProcedural)]]) {
    float4 c = procFlame(in.texPosition, p.time, p.seed, p.intensity, p.aspect, p.tint);
    if (max(max(c.r, c.g), max(c.b, c.a)) < 0.004) discard_fragment();
    return half4(c);
}

// Variables in constant address space.
constant float3 lightDirection = float3(0.1, 0.1, 1);
constant float  ambiantLightFraction = 0.25;

// Per-vertex input structure
struct MeshVertexInput {
    float3 position [[attribute(0)]];
    float3 normal   [[attribute(1)]];
    float2 texcoord [[attribute(2)]];
};

// Per-vertex output and per-fragment input
typedef struct {
    float4 position [[position]];
    half4 color;
    float2 texcoord;
    int    renderType;
    float  brightness;
    float  cosTheta;
} MeshShaderInOut;

// Vertex shader function
vertex MeshShaderInOut meshVertexShader(MeshVertexInput     in [[stage_in]],
                                        constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]]) {
    MeshShaderInOut out;
    
    //1. Vertex projection and translation
    float4 in_position = float4(in.position, 1.0);
    out.position = frameData.MVP * in_position;
    
    if (frameData.fragmentColor.a == 1.0) {
        // Normal of the the vertex, in world space
        float4x4 normalMatrix = frameData.useViewMatrix ? (frameData.viewMatrix * frameData.modelMatrix) : frameData.modelMatrix;
        float3 normal_cameraspace = ( normalMatrix * float4(in.normal,0)).xyz;

        // Normal of the computed fragment, in camera space
        float3 n = normalize( normal_cameraspace );
        // Direction of the light (from the fragment to the light)
        float3 l = normalize( lightDirection );
        float cosTheta = abs(clamp(dot( n, l ), -1.0, 1.0));

        float4 color = float4(cosTheta, cosTheta, cosTheta, 1.0);
        out.cosTheta = cosTheta;
        out.color = half4(frameData.fragmentColor * color)*(1.0-ambiantLightFraction)+ half4(frameData.fragmentColor*ambiantLightFraction);
    } else {
        out.color = half4(frameData.fragmentColor);
        out.cosTheta = 1.0f;
    }
    
    // Pass through texture coordinate
    out.texcoord = in.texcoord;
    out.renderType = frameData.renderType;
    out.brightness = frameData.brightness;
    return out;
}

vertex MeshShaderInOut meshWireframeVertexShader(MeshVertexInput     in [[stage_in]],
                                                 constant MTLFrameData  &frameData [[ buffer(BufferIndexFrameData) ]]) {
    MeshShaderInOut out;
    
    //1. Vertex projection and translation
    float4 in_position = float4(in.position, 1.0);
    out.position = frameData.MVP * in_position;
    
    out.color = half4(frameData.fragmentColor);
    
    // Pass through texture coordinate
    out.texcoord = in.texcoord;
    out.renderType = frameData.renderType;
    out.brightness = frameData.brightness;
    return out;
}

// Fragment shader function
fragment half4 meshTextureFragmentShader(MeshShaderInOut in [[stage_in]],
                                   texture2d<half>  diffuseTexture [[ texture(BufferIndexTexturePositions) ]]) {
    constexpr sampler defaultSampler(coord::normalized,
                                     address::repeat,
                                     filter::linear);
    
    // Blend texture color with input color and output to framebuffer
    half4 color =  diffuseTexture.sample(defaultSampler, float2(in.texcoord));
    color = half4( color.r * in.brightness, color.g * in.brightness, color.b * in.brightness, color.a );
    if (in.cosTheta != 1.0) {
        half3 c3 = half3(in.cosTheta * color.rgb)*(1.0 - ambiantLightFraction) + half3(color.rgb*ambiantLightFraction);
        color = half4(c3, color.a);
    }
    return color;
}
// Fragment shader function for the mesh solids
fragment half4 meshSolidFragmentShader(MeshShaderInOut in [[stage_in]]) {
    half4 color = in.color;
    return half4( color.r * in.brightness, color.g * in.brightness, color.b * in.brightness, color.a );
}
