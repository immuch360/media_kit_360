// Immuch360 (IMMUCH360-NOTE.md, patch 23): the stabilisation of a raw 360 video on macOS, a port to Swift of
// common/renderer/stabilization.h, which renderer C uses on Windows and Linux (patch 14). The same steps, constants and
// refusals, checked by macos/test/stabilization/main.swift with the test vectors of
// common/renderer/test/stabilization_test.cc.
//
// The app reads the motion track of the camera (Insta360 gyroscope, GoPro CORI and GRAV, DJI attitude) and gives one
// correction per frame, keyed on the presentation time of the frame. A point of the stitched sphere at direction d of
// the stitch's view frame (x right, y down, z forward) is shown at direction K d, K the rotation of the frame's
// correction quaternion (w, x, y, z). So the pass samples the stitch at K^T v for each output direction v
// (ProjectionShaders.metal, uCorrection).
//
// Which frame is drawn: the render API of libmpv gives no time with the frame it draws. mpv sets time-pos to the time
// of a frame when it hands that frame over, so time-pos read when mpv says it has a frame is that frame's time, unless
// the draw comes after the display time of the next frame, which mpv has then handed over: one frame late.
// [StabilizationFrameClock] tells the two cases apart with the target time of the frame (MPV_RENDER_PARAM_NEXT_FRAME_INFO;
// see the top of stabilization.h for the measures behind the rule). Where mpv gives no target time, time-pos as it is.
//
// No Metal, simd or FlutterMacOS here: the test builds this file with swiftc alone.

import Foundation

// The tests first (red): the shapes of the port, without its steps yet

enum StabilizationMath {
  static func slerp(_ a: [Double], _ b: [Double], _ share: Double) -> [Double] { a }

  static func matrixOf(_ q: [Double]) -> [Double] { [1, 0, 0, 0, 1, 0, 0, 0, 1] }
}

final class StabilizationTable {
  let timesUs: [Int64]
  let corrections: [Double]

  private init(timesUs: [Int64], corrections: [Double]) {
    self.timesUs = timesUs
    self.corrections = corrections
  }

  static func of(timesUs: [Int64], corrections: [Double]) -> (table: StabilizationTable?, reason: String?) {
    (StabilizationTable(timesUs: timesUs, corrections: corrections), nil)
  }

  var count: Int { timesUs.count }

  func quaternionAt(_ timeUs: Int64) -> [Double] { [1, 0, 0, 0] }

  func sampleMatrixAt(_ timeUs: Int64) -> [Float] { [1, 0, 0, 0, 1, 0, 0, 0, 1] }
}

struct StabilizationFrameClock {
  mutating func frameTime(timePos: Double, target givenTarget: Int64, now: Int64, speed givenSpeed: Double,
                          period: Double) -> Double {
    timePos
  }

  mutating func reset() {}
}
