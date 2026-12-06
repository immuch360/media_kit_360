// Immuch360 (IMMUCH360-NOTE.md, patch 22): what renderer C's stitches of the raw 360 cameras need on macOS, beside the
// Metal port of their GLSL (ProjectionShaders.metal, embedded in ProjectionMetalShaders.swift): the uniforms of a
// stitch by the names the plugin's Dart sends (projection_output.dart, the names of RawStitchShaders.kt), set as
// renderer C sets them (ProjectionRenderer::SetUniforms of common/renderer/projection_renderer.cc), and the view's
// uniforms of common/renderer/projection_view.h. No FlutterMacOS here: the test of the passes builds this file with
// swiftc alone.

import Foundation
import simd

/// Swift copy of ProjectionStitchUniforms of ProjectionShaders.metal: 3 x 3 matrices (three columns of 16 bytes each)
/// and 16 byte vectors only, which Swift and Metal lay out the same way. A uniform the setup does not name stays 0,
/// as an unset uniform of OpenGL does.
struct SpatialMetalStitchUniforms {
  // kFragmentCommon
  var uViewToSphere = matrix_identity_float3x3
  var uTanFov = SIMD4<Float>(-1, 1, 1, -1)
  /// x uSharp, y uTexelsPerPixel, zw uOutputSize
  var view = SIMD4<Float>(0, 0, 1, 1)
  // kFragmentStreams
  /// x uTracks, yz uEnabled, w uSecondTexture (two players for one raw file: Windows only, always 0 here)
  var streams = SIMD4<Float>(1, 1, 1, 0)
  /// x uStabilize (the stabilisation of patch 14, on macOS since patch 23: 1 while the frame drawn is corrected)
  var stabilize = SIMD4<Float>(0, 0, 0, 0)
  var uCorrection = matrix_identity_float3x3
  // kFragmentFisheye
  var uViewToLens0 = simd_float3x3()
  var uViewToLens1 = simd_float3x3()
  var uIntr0 = SIMD4<Float>()
  var uIntr1 = SIMD4<Float>()
  var uK0 = SIMD4<Float>()
  var uK1 = SIMD4<Float>()
  var uX0 = SIMD4<Float>()
  var uX1 = SIMD4<Float>()
  var uRegion0 = SIMD4<Float>()
  var uRegion1 = SIMD4<Float>()
  /// x uTexOf0, y uTexOf1, z uEquidistantFocal0, w uEquidistantFocal1
  var lenses = SIMD4<Float>()
  /// x uModel, y uSquare
  var model = SIMD4<Float>()
  /// xyz uTheta
  var uTheta = SIMD4<Float>()
  // kFragmentEac
  var uViewToCamera = simd_float3x3()
  var uFace = (
    simd_float3x3(), simd_float3x3(), simd_float3x3(), simd_float3x3(), simd_float3x3(), simd_float3x3()
  )
  /// xy of each: uFaceSlot0 to uFaceSlot5
  var uFaceSlot = (
    SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>()
  )
  var uEac = SIMD4<Float>()
  /// x uEacRight, yz uTrackSize
  var eac = SIMD4<Float>()

  /// Where each field starts, in bytes: the offsets of the Metal structure, which the test compares with this one's
  static let metalOffsets: [(String, Int)] = {
    var offsets: [(String, Int)] = []
    var at = 0
    for (name, size) in [
      ("uViewToSphere", 48), ("uTanFov", 16), ("view", 16), ("streams", 16), ("stabilize", 16), ("uCorrection", 48),
      ("uViewToLens0", 48), ("uViewToLens1", 48), ("uIntr0", 16), ("uIntr1", 16), ("uK0", 16), ("uK1", 16),
      ("uX0", 16), ("uX1", 16), ("uRegion0", 16), ("uRegion1", 16), ("lenses", 16), ("model", 16), ("uTheta", 16),
      ("uViewToCamera", 48), ("uFace", 288), ("uFaceSlot", 96), ("uEac", 16), ("eac", 16),
    ] {
      offsets.append((name, at))
      at += size
    }
    offsets.append(("end", at))
    return offsets
  }()
}

/// A stitch as SetProjection sets it up: kind 1 (a fisheye pair) or 2 (the EAC pair of a GoPro), the streams side by
/// side in the frame, which are decoded, and the uniforms of the lenses or the faces by name
struct SpatialMetalStitch: Equatable {
  var kind: Int
  var tracks: Int
  var enabled: SIMD2<Float>
  var uniforms: [String: [Float]]

  /// The uniforms Dart may set by name, with the number of values each takes (renderer C's IsStitchUniform; a list of
  /// another length is left out, as OpenGL refuses a glUniform of the wrong size)
  static let uniformSizes: [String: Int] = {
    var sizes: [String: Int] = [
      "uIntr0": 4, "uIntr1": 4, "uK0": 4, "uK1": 4, "uX0": 4, "uX1": 4, "uRegion0": 4, "uRegion1": 4, "uTexOf0": 1,
      "uTexOf1": 1, "uEquidistantFocal0": 1, "uEquidistantFocal1": 1, "uModel": 1, "uSquare": 1, "uTheta": 3,
      "uViewToLens0": 9, "uViewToLens1": 9, "uViewToCamera": 9, "uEac": 4, "uEacRight": 1, "uTrackSize": 2,
    ]
    for face in 0..<6 {
      sizes["uFace\(face)"] = 9
      sizes["uFaceSlot\(face)"] = 2
    }
    return sizes
  }()

  /// The fixed part of the uniforms (the streams, the lenses or the faces); the view's part is set at each draw
  func baseUniforms() -> SpatialMetalStitchUniforms {
    var u = SpatialMetalStitchUniforms()
    u.streams = SIMD4<Float>(Float(max(1, tracks)), enabled.x, enabled.y, 0)
    for (name, values) in uniforms {
      guard let size = Self.uniformSizes[name], values.count == size else { continue }
      Self.set(&u, name, values)
    }
    return u
  }

  /// Nine values column major, as RawStitchUniforms.columnMajor writes them and glUniformMatrix3fv reads them
  private static func matrix(_ v: [Float]) -> simd_float3x3 {
    simd_float3x3(columns: (SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])))
  }

  private static func vector(_ v: [Float]) -> SIMD4<Float> {
    SIMD4<Float>(v[0], v.count > 1 ? v[1] : 0, v.count > 2 ? v[2] : 0, v.count > 3 ? v[3] : 0)
  }

  private static func set(_ u: inout SpatialMetalStitchUniforms, _ name: String, _ v: [Float]) {
    switch name {
    case "uViewToLens0": u.uViewToLens0 = matrix(v)
    case "uViewToLens1": u.uViewToLens1 = matrix(v)
    case "uIntr0": u.uIntr0 = vector(v)
    case "uIntr1": u.uIntr1 = vector(v)
    case "uK0": u.uK0 = vector(v)
    case "uK1": u.uK1 = vector(v)
    case "uX0": u.uX0 = vector(v)
    case "uX1": u.uX1 = vector(v)
    case "uRegion0": u.uRegion0 = vector(v)
    case "uRegion1": u.uRegion1 = vector(v)
    case "uTexOf0": u.lenses.x = v[0]
    case "uTexOf1": u.lenses.y = v[0]
    case "uEquidistantFocal0": u.lenses.z = v[0]
    case "uEquidistantFocal1": u.lenses.w = v[0]
    case "uModel": u.model.x = v[0]
    case "uSquare": u.model.y = v[0]
    case "uTheta": u.uTheta = vector(v)
    case "uViewToCamera": u.uViewToCamera = matrix(v)
    case "uFace0": u.uFace.0 = matrix(v)
    case "uFace1": u.uFace.1 = matrix(v)
    case "uFace2": u.uFace.2 = matrix(v)
    case "uFace3": u.uFace.3 = matrix(v)
    case "uFace4": u.uFace.4 = matrix(v)
    case "uFace5": u.uFace.5 = matrix(v)
    case "uFaceSlot0": u.uFaceSlot.0 = vector(v)
    case "uFaceSlot1": u.uFaceSlot.1 = vector(v)
    case "uFaceSlot2": u.uFaceSlot.2 = vector(v)
    case "uFaceSlot3": u.uFaceSlot.3 = vector(v)
    case "uFaceSlot4": u.uFaceSlot.4 = vector(v)
    case "uFaceSlot5": u.uFaceSlot.5 = vector(v)
    case "uEac": u.uEac = vector(v)
    case "uEacRight": u.eac.x = v[0]
    case "uTrackSize":
      u.eac.y = v[0]
      u.eac.z = v[1]
    default: break
    }
  }

  /// The view's uniforms of renderer C for a window's view (projection_view.h, UniformsOf): uViewToSphere (the rows
  /// of Ry(yaw) Rx(pitch), turned into columns), uTanFov (a symmetric field of view [fovDegrees] high on an output of
  /// [width] x [height]), and the output pixels per radian at the view's centre, which uTexelsPerPixel divides
  static func viewUniforms(yawDegrees: Float, pitchDegrees: Float, fovDegrees: Float, width: Int, height: Int)
    -> (viewToSphere: simd_float3x3, tanFov: SIMD4<Float>, pixelsPerRadian: Double)
  {
    let degree = Double.pi / 180
    let yaw = Double(yawDegrees) * degree
    let pitch = min(max(Double(pitchDegrees), -90), 90) * degree
    let cy = cos(yaw)
    let sy = sin(yaw)
    let cp = cos(pitch)
    let sp = sin(pitch)
    let rows: [Double] = [
      cy, -sy * sp, sy * cp,
      0, cp, sp,
      -sy, -cy * sp, cy * cp,
    ]
    // Column i of the matrix is (rows[i], rows[3 + i], rows[6 + i])
    func column(_ i: Int) -> SIMD3<Float> { SIMD3(Float(rows[i]), Float(rows[3 + i]), Float(rows[6 + i])) }
    let fov = min(max(Double(fovDegrees), 1), 170) * degree
    let tanHalf = tan(fov / 2)
    let aspect = Double(width) / Double(max(1, height))
    let tangents = [-tanHalf * aspect, tanHalf * aspect, tanHalf, -tanHalf]
    let span = max(1e-6, tangents[2] - tangents[3])
    return (
      simd_float3x3(columns: (column(0), column(1), column(2))),
      SIMD4<Float>(Float(tangents[0]), Float(tangents[1]), Float(tangents[2]), Float(tangents[3])),
      Double(max(1, height)) / span
    )
  }
}
