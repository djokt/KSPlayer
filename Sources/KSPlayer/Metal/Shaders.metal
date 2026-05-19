//
//  Shaders.metal
#include <metal_stdlib>
using namespace metal;

struct VertexIn
{
    float4 pos [[attribute(0)]];
    float2 uv [[attribute(1)]];
};

struct VertexOut {
    float4 renderedCoordinate [[position]];
    float2 textureCoordinate;
};

vertex VertexOut mapTexture(VertexIn input [[stage_in]]) {
    VertexOut outVertex;
    outVertex.renderedCoordinate = input.pos;
    outVertex.textureCoordinate = input.uv;
    return outVertex;
}

vertex VertexOut mapSphereTexture(VertexIn input [[stage_in]], constant float4x4& uniforms [[ buffer(2) ]]) {
    VertexOut outVertex;
    outVertex.renderedCoordinate = uniforms * input.pos;
    outVertex.textureCoordinate = input.uv;
    return outVertex;
}

fragment half4 displayTexture(VertexOut mappingVertex [[ stage_in ]],
                              texture2d<half, access::sample> texture [[ texture(0) ]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);

    return half4(texture.sample(s, mappingVertex.textureCoordinate));
}

fragment half4 displayYUVTexture(VertexOut in [[ stage_in ]],
                                  texture2d<half> yTexture [[ texture(0) ]],
                                  texture2d<half> uTexture [[ texture(1) ]],
                                  texture2d<half> vTexture [[ texture(2) ]],
                                  sampler textureSampler [[ sampler(0) ]],
                                  constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                  constant float3& colorOffset [[ buffer(1) ]],
                                  constant uchar3& leftShift [[ buffer(2) ]])
{
    half3 yuv;
    yuv.x = yTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.y = uTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.z = vTexture.sample(textureSampler, in.textureCoordinate).r;
    return half4(half3x3(yuvToBGRMatrix)*(yuv*half3(leftShift)+half3(colorOffset)), 1);
}


fragment half4 displayNV12Texture(VertexOut in [[ stage_in ]],
                                  texture2d<half> lumaTexture [[ texture(0) ]],
                                  texture2d<half> chromaTexture [[ texture(1) ]],
                                  sampler textureSampler [[ sampler(0) ]],
                                  constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                  constant float3& colorOffset [[ buffer(1) ]],
                                  constant uchar3& leftShift [[ buffer(2) ]])
{
    half3 yuv;
    yuv.x = lumaTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.yz = chromaTexture.sample(textureSampler, in.textureCoordinate).rg;
    return half4(half3x3(yuvToBGRMatrix)*(yuv*half3(leftShift)+half3(colorOffset)), 1);
}

half3 shaderLinearize(half3 rgb) {
    rgb = pow(max(rgb,0), half3(4096.0/(2523 * 128)));
    rgb = max(rgb - half3(3424./4096), 0.0) / (half3(2413./4096 * 32) - half3(2392./4096 * 32) * rgb);
    rgb = pow(rgb, half3(4096.0 * 4 / 2610));
    return rgb;
}

half3 shaderDeLinearize(half3 rgb) {
    rgb = pow(max(rgb,0), half3(2610./4096 / 4));
    rgb = (half3(3424./4096) - half3(2413./4096 * 32) * rgb) / (half3(1.0) + half3(2392./4096 * 32) * rgb);
    rgb = pow(rgb, half3(2523./4096 * 128));
    return rgb;
}

fragment half4 displayYCCTexture(VertexOut in [[ stage_in ]],
                                  texture2d<half> lumaTexture [[ texture(0) ]],
                                  texture2d<half> chromaTexture [[ texture(1) ]],
                                  sampler textureSampler [[ sampler(0) ]],
                                  constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                  constant float3& colorOffset [[ buffer(1) ]],
                                  constant uchar3& leftShift [[ buffer(2) ]])
{
    half3 ipt;
    ipt.x = lumaTexture.sample(textureSampler, in.textureCoordinate).r;
    ipt.yz = chromaTexture.sample(textureSampler, in.textureCoordinate).rg;
//    half3x3 ipt2lms = half3x3{{1, 0.1952, 0.4104}, {1, -0.2278, 0.2264}, {1, 0.0652, -1.3538}};
//    half3x3 lms2rgb = half3x3{{3.238998, -0.719461, -0.002862}, {-2.272734, 1.874998, -0.268066}, {0.086733, -0.158947, 1.074494}};
    half3x3 ipt2lms = half3x3{{1, 799/8192, 1681/8192}, {1, -933/8192, 1091/8192}, {1, 267/8192, -5545/8192}};
    half3x3 lms2rgb = half3x3{{3.43661, -0.79133, -0.0259499}, {-2.50645, 1.98360, -0.0989137}, {0.06984, -0.192271, 1.12486}};
    half3 lms = ipt2lms*ipt;
    lms = shaderLinearize(lms);
    half3 rgb = lms2rgb*lms;
    rgb = shaderDeLinearize(rgb);
    return half4(rgb, 1);
}

// =========================================================================
// Dolby Vision display management
//
// The base layer decoded by FFmpeg is combined with the dynamic metadata
// parsed from the HEVC RPU by libdovi. This stage applies the L2/L8 trim
// pass and a BT.2390 tone-mapping curve driven by the per-frame L1
// statistics, mapping the content into the target display's PQ range.
// =========================================================================

// Layout-compatible with the Swift `DoviToneMapParameters` struct.
struct DoviToneMapParameters {
    uint  profile;
    uint  hasTrim;
    float srcMinPQ;
    float srcMaxPQ;
    float srcAvgPQ;
    float dstMinPQ;
    float dstMaxPQ;
    float trimSlope;
    float trimOffset;
    float trimPower;
    float trimChromaWeight;
    float trimSaturationGain;
    float msWeight;
    float reserved;
};

// SMPTE ST 2084 (PQ) EOTF / inverse-EOTF in float precision.
float3 doviPQToLinear(float3 e)
{
    float3 p = pow(max(e, 0.0), 1.0 / 78.84375);
    float3 num = max(p - 0.8359375, 0.0);
    float3 den = 18.8515625 - 18.6875 * p;
    return pow(num / den, 1.0 / 0.1593017578125);
}

float3 doviLinearToPQ(float3 y)
{
    float3 ym1 = pow(max(y, 0.0), 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * ym1) / (1.0 + 18.6875 * ym1), 78.84375);
}

// BT.2390 EETF: tone-maps a single PQ-encoded channel from the source
// luminance range into the destination display range using a Hermite knee.
float doviBT2390(float e, constant DoviToneMapParameters &p)
{
    float range = max(p.srcMaxPQ - p.srcMinPQ, 1e-4);
    float e1 = clamp((e - p.srcMinPQ) / range, 0.0, 1.0);
    float minLum = clamp((p.dstMinPQ - p.srcMinPQ) / range, 0.0, 1.0);
    float maxLum = clamp((p.dstMaxPQ - p.srcMinPQ) / range, 0.0, 1.0);

    float ks = 1.5 * maxLum - 0.5;        // knee start
    float e2 = e1;
    if (ks < 1.0 && e1 > ks) {
        float t = (e1 - ks) / (1.0 - ks);
        float t2 = t * t;
        float t3 = t2 * t;
        e2 = (2.0 * t3 - 3.0 * t2 + 1.0) * ks
           + (t3 - 2.0 * t2 + t) * (1.0 - ks)
           + (-2.0 * t3 + 3.0 * t2) * maxLum;
    }
    // Lift the shadows toward the display's black level.
    float e3 = e2 + minLum * pow(1.0 - e2, 4.0);
    return clamp(e3, 0.0, 1.0) * range + p.srcMinPQ;
}

// Applies the L2/L8 trim pass (lift / gain / gamma / saturation) in the
// linear domain. Trim code words are 12-bit with 2048 == neutral.
float3 doviApplyTrims(float3 lin, constant DoviToneMapParameters &p)
{
    float gain  = p.trimSlope / 2048.0;
    float lift  = (p.trimOffset - 2048.0) / 2048.0 * 0.01;
    float gamma = 2048.0 / max(p.trimPower, 1.0);
    lin = pow(max(lin * gain + lift, 0.0), gamma);

    float luma = dot(lin, float3(0.2627, 0.6780, 0.0593));
    float sat = p.trimSaturationGain / 2048.0;
    return mix(float3(luma), lin, sat);
}

// Full Dolby Vision display-management stage on PQ-encoded BT.2020 RGB.
float3 doviDisplayManagement(float3 pqRGB, constant DoviToneMapParameters &p)
{
    float3 lin = doviPQToLinear(pqRGB);
    if (p.hasTrim != 0u) {
        lin = doviApplyTrims(lin, p);
    }
    float3 pq = doviLinearToPQ(lin);
    pq.r = doviBT2390(pq.r, p);
    pq.g = doviBT2390(pq.g, p);
    pq.b = doviBT2390(pq.b, p);
    return clamp(pq, 0.0, 1.0);
}

// Dolby Vision profile 7 / 8 — 3-plane HDR10-compatible base layer.
fragment half4 displayDoviYUVTexture(VertexOut in [[ stage_in ]],
                                     texture2d<half> yTexture [[ texture(0) ]],
                                     texture2d<half> uTexture [[ texture(1) ]],
                                     texture2d<half> vTexture [[ texture(2) ]],
                                     sampler textureSampler [[ sampler(0) ]],
                                     constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                     constant float3& colorOffset [[ buffer(1) ]],
                                     constant uchar3& leftShift [[ buffer(2) ]],
                                     constant DoviToneMapParameters& dovi [[ buffer(3) ]])
{
    half3 yuv;
    yuv.x = yTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.y = uTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.z = vTexture.sample(textureSampler, in.textureCoordinate).r;
    float3 rgb = yuvToBGRMatrix * float3(yuv * half3(leftShift) + half3(colorOffset));
    rgb = doviDisplayManagement(rgb, dovi);
    return half4(half3(rgb), 1.0);
}

// Dolby Vision profile 7 / 8 — 2-plane (NV12 / P010) base layer.
fragment half4 displayDoviNV12Texture(VertexOut in [[ stage_in ]],
                                      texture2d<half> lumaTexture [[ texture(0) ]],
                                      texture2d<half> chromaTexture [[ texture(1) ]],
                                      sampler textureSampler [[ sampler(0) ]],
                                      constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                      constant float3& colorOffset [[ buffer(1) ]],
                                      constant uchar3& leftShift [[ buffer(2) ]],
                                      constant DoviToneMapParameters& dovi [[ buffer(3) ]])
{
    half3 yuv;
    yuv.x = lumaTexture.sample(textureSampler, in.textureCoordinate).r;
    yuv.yz = chromaTexture.sample(textureSampler, in.textureCoordinate).rg;
    float3 rgb = yuvToBGRMatrix * float3(yuv * half3(leftShift) + half3(colorOffset));
    rgb = doviDisplayManagement(rgb, dovi);
    return half4(half3(rgb), 1.0);
}

// Dolby Vision profile 5 — 3-plane IPT-PQ-c2 single layer.
// Note: this uses fixed IPT<->RGB matrices rather than the per-frame
// ycc_to_rgb / rgb_to_lms matrices carried in the RPU, so the colour
// reconstruction is an approximation.
fragment half4 displayDoviIPTTexture(VertexOut in [[ stage_in ]],
                                     texture2d<half> iTexture [[ texture(0) ]],
                                     texture2d<half> pTexture [[ texture(1) ]],
                                     texture2d<half> tTexture [[ texture(2) ]],
                                     sampler textureSampler [[ sampler(0) ]],
                                     constant float3x3& yuvToBGRMatrix [[ buffer(0) ]],
                                     constant float3& colorOffset [[ buffer(1) ]],
                                     constant uchar3& leftShift [[ buffer(2) ]],
                                     constant DoviToneMapParameters& dovi [[ buffer(3) ]])
{
    float3 ipt;
    ipt.x = float(iTexture.sample(textureSampler, in.textureCoordinate).r) * float(leftShift.x);
    ipt.y = float(pTexture.sample(textureSampler, in.textureCoordinate).r) * float(leftShift.y);
    ipt.z = float(tTexture.sample(textureSampler, in.textureCoordinate).r) * float(leftShift.z);
    ipt.yz -= 0.5;
    float3x3 ipt2lms = float3x3(float3(1.0, 1.0, 1.0),
                                float3(799.0 / 8192.0, -933.0 / 8192.0, 267.0 / 8192.0),
                                float3(1681.0 / 8192.0, 1091.0 / 8192.0, -5545.0 / 8192.0));
    float3x3 lms2rgb = float3x3(float3(3.43661, -0.79133, -0.0259499),
                                float3(-2.50645, 1.98360, -0.0989137),
                                float3(0.06984, -0.192271, 1.12486));
    float3 lms = doviPQToLinear(ipt2lms * ipt);
    float3 rgb = doviLinearToPQ(lms2rgb * lms);
    rgb = doviDisplayManagement(rgb, dovi);
    return half4(half3(rgb), 1.0);
}
