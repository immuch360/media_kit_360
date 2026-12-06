// Immuch360 (IMMUCH360-NOTE.md, patch 22): written by macos/spatial/embed_shaders.py from
// macos/spatial/ProjectionShaders.metal, renderer C's stitches of the raw 360 cameras ported from
// common/renderer/projection_shaders.h. Do not edit by hand.
// SHA-256 of the Metal source: 915e1caba32c62bc0baad28f83a5294fcebeda55a9c6daf24f710ba04d59f230

enum ProjectionMetalShaders {
  static let sha256 = "915e1caba32c62bc0baad28f83a5294fcebeda55a9c6daf24f710ba04d59f230"

  static let source = #"""
#include <metal_stdlib>
using namespace metal;

// Immuch360 (IMMUCH360-NOTE.md of media_kit_video, patch 22): renderer C's stitches of the raw 360 cameras on macOS, a
// line by line port of kinds 1 (a fisheye pair) and 2 (the EAC pair of a GoPro .360) of common/renderer/
// projection_shaders.h from GLSL ES 3.00 to the Metal Shading Language: kFragmentCommon, kFragmentStreams,
// kFragmentFisheye, kFragmentEac and kFragmentMain, in their order, under their names, with their constants. Windows
// and Linux draw with that file, so a frame and a view give the same picture on the three systems (the CI compares the
// Metal view with Mesa's of the same frame, macos/test/spatial/main.swift and linux/test/stitch_reference.cc).
//
// What differs from the GLSL, and why:
// - Metal has no uniforms by name: they come in one buffer, ProjectionStitchUniforms (the same fields in
//   SpatialMetalStitch.swift); the scalars and the two dimensional ones share a float4 each, read back into their GLSL
//   names at the top of each function, so the lines below are those of the GLSL;
// - the frame is mpv's pixel buffer read in place (no intermediate texture), sampled as renderer C samples its
//   intermediate texture: linear, repeating across the longitude (s), clamped at the poles (t);
// - Metal's clip space has y up where renderer C's vPosition has y = -1 on the first row of the output: the vertex
//   function turns it over, so vPosition means the same in both;
// - GLSL's two argument atan is atan2 here; the library is compiled without fast math (SpatialMetalRenderer), as the
//   highp floats of GLSL ES.
// Two players for one raw file (uSecondTexture) are Windows only: the second texture is the frame again, never read.

struct ProjectionStitchUniforms {
  // kFragmentCommon
  float3x3 uViewToSphere;
  float4 uTanFov;
  float4 view;           // x uSharp, y uTexelsPerPixel, zw uOutputSize
  // kFragmentStreams
  float4 streams;        // x uTracks, yz uEnabled, w uSecondTexture
  float4 stabilize;      // x uStabilize
  float3x3 uCorrection;
  // kFragmentFisheye
  float3x3 uViewToLens0;
  float3x3 uViewToLens1;
  float4 uIntr0;
  float4 uIntr1;
  float4 uK0;
  float4 uK1;
  float4 uX0;
  float4 uX1;
  float4 uRegion0;
  float4 uRegion1;
  float4 lenses;         // x uTexOf0, y uTexOf1, z uEquidistantFocal0, w uEquidistantFocal1
  float4 model;          // x uModel, y uSquare
  float4 uTheta;         // xyz
  // kFragmentEac
  float3x3 uViewToCamera;
  float3x3 uFace[6];
  float4 uFaceSlot[6];   // xy
  float4 uEac;
  float4 eac;            // x uEacRight, yz uTrackSize
};

struct ProjectionVaryings {
  float4 position [[position]];
  float2 vPosition;
};

// One triangle that covers the output; vPosition is the position in normalised device coordinates, y = -1 on the
// first row of the output (renderer C's kVertexSource)
vertex ProjectionVaryings projectionVertex(uint vertexId [[vertex_id]]) {
  float2 p = float2(float((vertexId << 1) & 2u), float(vertexId & 2u)) * 2.0 - 1.0;
  ProjectionVaryings out;
  out.position = float4(p, 0.0, 1.0);
  // Metal's clip space has y = +1 on the first row
  out.vPosition = float2(p.x, -p.y);
  return out;
}

// The intermediate texture of renderer C: GL_LINEAR, GL_REPEAT across, GL_CLAMP_TO_EDGE up and down
constexpr sampler projectionFrame(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);

constant float PI = 3.14159265358979;

// MARK: - kFragmentCommon

// Catmull-Rom over the 4 x 4 texels of source around st, in nine bilinear reads (the weights of the two middle texels
// of each axis folded into one read)
static float4 catmullRomOf(texture2d<float> source, float2 st) {
  float2 size = float2(float(source.get_width()), float(source.get_height()));
  float2 position = st * size;
  float2 centre1 = floor(position - 0.5) + 0.5;
  float2 f = position - centre1;
  float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
  float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
  float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
  float2 w3 = f * f * (-0.5 + 0.5 * f);
  float2 w12 = w1 + w2;
  float2 t0 = (centre1 - 1.0) / size;
  float2 t3 = (centre1 + 2.0) / size;
  float2 t12 = (centre1 + w2 / w12) / size;
  float4 c = source.sample(projectionFrame, float2(t0.x, t0.y)) * w0.x * w0.y;
  c += source.sample(projectionFrame, float2(t12.x, t0.y)) * w12.x * w0.y;
  c += source.sample(projectionFrame, float2(t3.x, t0.y)) * w3.x * w0.y;
  c += source.sample(projectionFrame, float2(t0.x, t12.y)) * w0.x * w12.y;
  c += source.sample(projectionFrame, float2(t12.x, t12.y)) * w12.x * w12.y;
  c += source.sample(projectionFrame, float2(t3.x, t12.y)) * w3.x * w12.y;
  c += source.sample(projectionFrame, float2(t0.x, t3.y)) * w0.x * w3.y;
  c += source.sample(projectionFrame, float2(t12.x, t3.y)) * w12.x * w3.y;
  c += source.sample(projectionFrame, float2(t3.x, t3.y)) * w3.x * w3.y;
  return clamp(c, 0.0, 1.0);
}

// The colour at a point of the frame (fractions, top left origin)
static float3 sampleFrame(texture2d<float> uSource, constant ProjectionStitchUniforms &u, float2 frame) {
  float uSharp = u.view.x;
  float uTexelsPerPixel = u.view.y;
  if (uSharp > 0.5 && uTexelsPerPixel < 1.25) {
    return catmullRomOf(uSource, frame).rgb;
  }
  return uSource.sample(projectionFrame, frame).rgb;
}

// MARK: - kFragmentStreams

static float3 sampleSecond(texture2d<float> uSource1, constant ProjectionStitchUniforms &u, float2 frame) {
  float uSharp = u.view.x;
  float uTexelsPerPixel = u.view.y;
  if (uSharp > 0.5 && uTexelsPerPixel < 1.25) {
    return catmullRomOf(uSource1, frame).rgb;
  }
  return uSource1.sample(projectionFrame, frame).rgb;
}

// Fraction of stream tex (top left origin) to its colour
static float3 sampleTexture(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                            float tex, float2 frac) {
  float uTracks = u.streams.x;
  float uSecondTexture = u.streams.w;
  if (uSecondTexture > 0.5) {
    return tex < 0.5 ? sampleFrame(uSource, u, frac) : sampleSecond(uSource1, u, frac);
  }
  return sampleFrame(uSource, u, float2((tex + frac.x) / uTracks, frac.y));
}

static float enabledOf(constant ProjectionStitchUniforms &u, float tex) {
  float2 uEnabled = u.streams.yz;
  return tex < 0.5 ? uEnabled.x : uEnabled.y;
}

// Half a texel of a stream, in fractions of it: the reads of a lens stay that far inside its region, so that a
// bilinear read never mixes in the lens next to it
static float2 halfTexelOfStreams(texture2d<float> uSource, constant ProjectionStitchUniforms &u) {
  float uTracks = u.streams.x;
  float uSecondTexture = u.streams.w;
  float2 size = float2(float(uSource.get_width()), float(uSource.get_height()));
  if (uSecondTexture > 0.5) {
    return float2(0.5) / size;
  }
  return float2(0.5 * uTracks, 0.5) / size;
}

// MARK: - kFragmentFisheye

// Canvas pixel (x right, y down, lens-local) that sees the direction d of the lens frame
static float2 projectLens(constant ProjectionStitchUniforms &u, float3 d, float4 intr, float4 k, float4 x, float focal,
                          float theta) {
  float uModel = u.model.x;
  if (uModel < 0.5) {
    float2 m = d.xy / max(d.z + x.y, 1e-3);
    float r2 = dot(m, m);
    float radial = 1.0 + r2 * (k.x + r2 * (k.y + r2 * (k.z + r2 * (k.w + r2 * x.x))));
    float2 t = float2(2.0 * x.z * m.x * m.y + x.w * (r2 + 2.0 * m.x * m.x),
                      x.z * (r2 + 2.0 * m.y * m.y) + 2.0 * x.w * m.x * m.y);
    return intr.xy * (radial * m + t) + intr.zw;
  }
  float q = length(d.xy);
  float2 uu = q > 1e-7 ? d.xy / q : float2(0.0);
  if (uModel < 1.5) return intr.zw + focal * theta * uu;
  float t2 = theta * theta;
  float thetaD = theta * (1.0 + t2 * (k.x + t2 * (k.y + t2 * (k.z + t2 * (k.w + t2 * x.x)))));
  return intr.zw + intr.xy * thetaD * uu;
}

// The colour a lens sees in the direction v, its blend weight in .a; seen is 1 when the lens sees v at all
static float4 sampleLens(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                         float3 v, float3x3 viewToLens, float4 intr, float4 k, float4 x, float focal, float4 region,
                         float2 halfTexel, float tex, thread float &theta, thread float &seen) {
  float uSquare = u.model.y;
  float3 uTheta = u.uTheta.xyz;
  float3 d = normalize(viewToLens * v);
  theta = atan2(length(d.xy), d.z);
  seen = 0.0;
  if (enabledOf(u, tex) < 0.5 || theta >= uTheta.x) return float4(0.0);
  float2 local = projectLens(u, d, intr, k, x, focal, theta) / uSquare;
  if (local.x < 0.0 || local.y < 0.0 || local.x >= 1.0 || local.y >= 1.0) return float4(0.0);
  float2 frac = clamp(region.xy + local * region.zw, region.xy + halfTexel, region.xy + region.zw - halfTexel);
  seen = 1.0;
  return float4(sampleTexture(uSource, uSource1, u, tex, frac), 1.0 - smoothstep(uTheta.y, uTheta.z, theta));
}

static float3 stitchFisheye(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                            float3 v) {
  float uTexOf0 = u.lenses.x;
  float uTexOf1 = u.lenses.y;
  float uEquidistantFocal0 = u.lenses.z;
  float uEquidistantFocal1 = u.lenses.w;
  float2 halfTexel = halfTexelOfStreams(uSource, u);
  float theta0;
  float theta1;
  float seen0;
  float seen1;
  float4 a = sampleLens(uSource, uSource1, u, v, u.uViewToLens0, u.uIntr0, u.uK0, u.uX0, uEquidistantFocal0,
                        u.uRegion0, halfTexel, uTexOf0, theta0, seen0);
  float4 b = sampleLens(uSource, uSource1, u, v, u.uViewToLens1, u.uIntr1, u.uK1, u.uX1, uEquidistantFocal1,
                        u.uRegion1, halfTexel, uTexOf1, theta1, seen1);
  float sum = a.a + b.a;
  if (sum > 0.0) return (a.rgb * a.a + b.rgb * b.a) / sum;
  if (seen0 > 0.5 && seen1 > 0.5) return theta0 <= theta1 ? a.rgb : b.rgb;
  if (seen0 > 0.5) return a.rgb;
  if (seen1 > 0.5) return b.rgb;
  return float3(0.0);
}

// MARK: - kFragmentEac

static void pickFace(float3x3 face, float2 slot, float3 c, thread float3 &best, thread float2 &bestSlot) {
  float3 q = face * c;
  if (q.z > best.z) {
    best = q;
    bestSlot = slot;
  }
}

// Pixel of a track at its declared size (pixel centres at half pixels) to its colour
static float3 sampleTrack(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                          float tex, float2 xy) {
  float2 uTrackSize = u.eac.yz;
  return sampleTexture(uSource, uSource1, u, tex, xy / uTrackSize);
}

static float3 stitchEac(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                        float3 v) {
  float4 uEac = u.uEac;
  float uEacRight = u.eac.x;
  float3 c = u.uViewToCamera * v;
  float3 q = float3(0.0, 0.0, -2.0);
  float2 ts = float2(0.0);
  pickFace(u.uFace[0], u.uFaceSlot[0].xy, c, q, ts);
  pickFace(u.uFace[1], u.uFaceSlot[1].xy, c, q, ts);
  pickFace(u.uFace[2], u.uFaceSlot[2].xy, c, q, ts);
  pickFace(u.uFace[3], u.uFaceSlot[3].xy, c, q, ts);
  pickFace(u.uFace[4], u.uFaceSlot[4].xy, c, q, ts);
  pickFace(u.uFace[5], u.uFaceSlot[5].xy, c, q, ts);
  if (enabledOf(u, ts.x) < 0.5) return float3(0.0);
  float f = uEac.x;
  float halfW = uEac.y;
  float ovl = uEac.z;
  float mid = uEac.w;
  float col = (atan(q.x / q.z) * 4.0 / PI + 1.0) * 0.5 * f;
  float row = clamp((atan(q.y / q.z) * 4.0 / PI + 1.0) * 0.5 * f, 0.5, f - 0.5);
  if (ts.y > 0.5 && ts.y < 1.5) {
    return sampleTrack(uSource, uSource1, u, ts.x, float2(clamp(mid + col, mid + 0.5, mid + f - 0.5), row));
  }
  float base = ts.y < 0.5 ? 0.0 : uEacRight;
  float wb = ovl > 0.0 ? clamp((col - 0.5 - (f - halfW)) / ovl, 0.0, 1.0) : step(halfW, col);
  float xa = clamp(base + col, base + 0.5, base + halfW - 0.5);
  float xb = clamp(base + halfW + col - (f - halfW), base + halfW + 0.5, base + 2.0 * halfW - 0.5);
  return mix(sampleTrack(uSource, uSource1, u, ts.x, float2(xa, row)),
             sampleTrack(uSource, uSource1, u, ts.x, float2(xb, row)), wb);
}

// MARK: - kFragmentMain

template <int KIND>
static float3 sampleView(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                         float2 position) {
  // The first row of the output (position.y = -1) is the top of the view
  float2 t = position * 0.5 + 0.5;
  float4 uTanFov = u.uTanFov;
  float3 ray = float3(mix(uTanFov.x, uTanFov.y, t.x), mix(uTanFov.z, uTanFov.w, t.y), 1.0);
  float3 d = normalize(u.uViewToSphere * ray);
  // The stitches take y down: (cos lat sin lon, -sin lat, cos lat cos lon)
  float3 v = float3(d.x, -d.y, d.z);
  if (u.stabilize.x > 0.5) {
    v = u.uCorrection * v;
  }
  return KIND == 1 ? stitchFisheye(uSource, uSource1, u, v) : stitchEac(uSource, uSource1, u, v);
}

template <int KIND>
static float4 projectionMain(texture2d<float> uSource, texture2d<float> uSource1, constant ProjectionStitchUniforms &u,
                             float2 vPosition) {
  float uSharp = u.view.x;
  float uTexelsPerPixel = u.view.y;
  float2 uOutputSize = u.view.zw;
  float3 colour;
  if (uSharp > 0.5 && uTexelsPerPixel >= 1.25) {
    // Four reads on a rotated grid inside the pixel
    float2 pixel = 2.0 / uOutputSize;
    colour = 0.25 * (sampleView<KIND>(uSource, uSource1, u, vPosition + pixel * float2(-0.125, -0.375)) +
                     sampleView<KIND>(uSource, uSource1, u, vPosition + pixel * float2(0.375, -0.125)) +
                     sampleView<KIND>(uSource, uSource1, u, vPosition + pixel * float2(0.125, 0.375)) +
                     sampleView<KIND>(uSource, uSource1, u, vPosition + pixel * float2(-0.375, 0.125)));
  } else {
    colour = sampleView<KIND>(uSource, uSource1, u, vPosition);
  }
  return float4(colour, 1.0);
}

// PROJECTION_KIND 1: a pair of fisheye lenses (Mei, equidistant, Kannala-Brandt)
fragment float4 projectionFisheyeFragment(ProjectionVaryings in [[stage_in]],
                                          texture2d<float> uSource [[texture(0)]],
                                          texture2d<float> uSource1 [[texture(1)]],
                                          constant ProjectionStitchUniforms &u [[buffer(0)]]) {
  return projectionMain<1>(uSource, uSource1, u, in.vPosition);
}

// PROJECTION_KIND 2: the two EAC tracks of a GoPro .360
fragment float4 projectionEacFragment(ProjectionVaryings in [[stage_in]],
                                      texture2d<float> uSource [[texture(0)]],
                                      texture2d<float> uSource1 [[texture(1)]],
                                      constant ProjectionStitchUniforms &u [[buffer(0)]]) {
  return projectionMain<2>(uSource, uSource1, u, in.vPosition);
}
"""#
}
