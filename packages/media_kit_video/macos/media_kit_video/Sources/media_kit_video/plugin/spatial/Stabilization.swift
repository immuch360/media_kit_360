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

enum StabilizationMath {
  /// The rotation blended between [a] and [b] at [share] (0 at a, 1 at b), along the shorter arc, unit long;
  /// quaternions (w, x, y, z)
  static func slerp(_ a: [Double], _ b: [Double], _ share: Double) -> [Double] {
    var dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
    let sign = dot < 0.0 ? -1.0 : 1.0
    dot *= sign
    var wa: Double
    var wb: Double
    if dot > 1.0 - 1e-10 {
      wa = 1.0 - share
      wb = share
    } else {
      let angle = acos(min(1.0, dot))
      let sine = sin(angle)
      wa = sin((1.0 - share) * angle) / sine
      wb = sin(share * angle) / sine
    }
    wb *= sign
    var out = [Double](repeating: 0, count: 4)
    var norm = 0.0
    for i in 0..<4 {
      out[i] = wa * a[i] + wb * b[i]
      norm += out[i] * out[i]
    }
    norm = norm.squareRoot()
    for i in 0..<4 {
      out[i] /= norm
    }
    return out
  }

  /// The rotation matrix of the unit quaternion [q] (w, x, y, z), acting on vectors, row major
  static func matrixOf(_ q: [Double]) -> [Double] {
    let w = q[0]
    let x = q[1]
    let y = q[2]
    let z = q[3]
    return [
      1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y),
      2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x),
      2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y),
    ]
  }
}

/// The corrections of a video, one per frame, as the app gives them
final class StabilizationTable {
  let timesUs: [Int64]
  let corrections: [Double]

  private init(timesUs: [Int64], corrections: [Double]) {
    self.timesUs = timesUs
    self.corrections = corrections
  }

  /// The table of [timesUs] (rising) and [corrections] (four values a frame, unit quaternions), or nil with the reason
  /// for one that cannot be used
  static func of(timesUs: [Int64], corrections: [Double]) -> (table: StabilizationTable?, reason: String?) {
    if timesUs.isEmpty {
      return (nil, "no frame")
    }
    if corrections.count != 4 * timesUs.count {
      return (nil, "\(corrections.count) values for \(timesUs.count) frames")
    }
    for i in 1..<max(1, timesUs.count) where timesUs[i] <= timesUs[i - 1] {
      return (nil, "frame \(i) does not follow the one before it")
    }
    for i in 0..<timesUs.count {
      let q = corrections[(4 * i)..<(4 * i + 4)]
      let norm = q.reduce(0.0) { $0 + $1 * $1 }.squareRoot()
      if !norm.isFinite || abs(norm - 1.0) > 1e-3 {
        return (nil, "frame \(i) has a correction that is no rotation")
      }
    }
    return (StabilizationTable(timesUs: timesUs, corrections: corrections), nil)
  }

  var count: Int { timesUs.count }

  /// The correction at [timeUs] of the timeline: the one of the frame at that time, blended (slerp) between the frames
  /// around it, the first or the last one outside them
  func quaternionAt(_ timeUs: Int64) -> [Double] {
    if timeUs <= timesUs[0] {
      return copy(0)
    }
    if timeUs >= timesUs[timesUs.count - 1] {
      return copy(timesUs.count - 1)
    }
    // The first frame after timeUs (std::upper_bound), so the last one at or before it is the one before
    var low = 0
    var high = timesUs.count
    while low < high {
      let middle = (low + high) / 2
      if timesUs[middle] <= timeUs {
        low = middle + 1
      } else {
        high = middle
      }
    }
    let after = low
    let before = after - 1
    let share = Double(timeUs - timesUs[before]) / Double(timesUs[after] - timesUs[before])
    return StabilizationMath.slerp(copy(before), copy(after), share)
  }

  /// What the pass takes as uCorrection at [timeUs]: K^T, nine values column major (as glUniformMatrix3fv reads them,
  /// and as a Metal float3x3 is made from its columns), which is K row major
  func sampleMatrixAt(_ timeUs: Int64) -> [Float] {
    StabilizationMath.matrixOf(quaternionAt(timeUs)).map { Float($0) }
  }

  private func copy(_ frame: Int) -> [Double] {
    Array(corrections[(4 * frame)..<(4 * frame + 4)])
  }
}

/// The time of the frame mpv hands over, from what can be read when mpv says it has one (see the top of this file)
struct StabilizationFrameClock {
  private var hasReference = false
  private var referenceTarget: Int64 = 0
  private var referenceTime = 0.0

  /// [timePos], mpv's time-pos in seconds read right before the frame is drawn; [target] the frame's target time
  /// (mpv_render_frame_info), 0 when mpv gives none; [now] mpv_get_time_us() read with it; [speed] the playback speed;
  /// [period] the file's frame duration in seconds. The target time is in microseconds in the API's words, in
  /// nanoseconds in mpv 0.41: a target far beyond [now] is taken for nanoseconds.
  mutating func frameTime(timePos: Double, target givenTarget: Int64, now: Int64, speed givenSpeed: Double,
                          period: Double) -> Double {
    var target = givenTarget
    if target <= 0 || now <= 0 || !(period > 0.0) {
      return timePos
    }
    // target > 50 * now, without the trap of an overflow (50 * now beyond Int64 is beyond any target)
    let (fifty, overflow) = now.multipliedReportingOverflow(by: 50)
    if !overflow && target > fifty {
      target /= 1000
    }
    let speed = givenSpeed > 0.0 ? givenSpeed : 1.0
    let late = Double(now &- target) / 1e6
    if late < 0.75 * period / speed {
      // In time: the next frame was not handed over yet
      hasReference = true
      referenceTarget = target
      referenceTime = timePos
      return timePos
    }
    if !hasReference || abs(Double(target &- referenceTarget)) > 2e6 {
      return timePos
    }
    // Late: time-pos is this frame's or the next one's, whichever the timeline of the last frame drawn in time puts
    // nearer to this frame's target time; neither near it (a seek), time-pos
    let expected = referenceTime + Double(target &- referenceTarget) / 1e6 * speed
    if abs(expected - timePos) > 2.0 * period {
      return timePos
    }
    let previous = timePos - period
    return abs(previous - expected) < abs(timePos - expected) ? previous : timePos
  }

  mutating func reset() {
    hasReference = false
  }
}
