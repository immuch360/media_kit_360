// Immuch360 (IMMUCH360-NOTE.md, patch 23): the tests of the Swift port of common/renderer/stabilization.h
// (plugin/spatial/Stabilization.swift) with the test vectors of common/renderer/test/stabilization_test.cc, the same
// checks in the same order, and the stabilisation of one player on macOS (plugin/spatial/SpatialMetalStabilization.swift)
// with fake times of mpv: no Metal, no mpv, no Flutter.
//
//   cd packages/media_kit_video/macos
//   xcrun swiftc -O -o /tmp/stabilization_test media_kit_video/Sources/media_kit_video/plugin/spatial/Stabilization.swift \
//     media_kit_video/Sources/media_kit_video/plugin/spatial/SpatialMetalStabilization.swift \
//     test/stabilization/main.swift && /tmp/stabilization_test
//
// The sign convention is pinned as the Android player pins it (StabilizationTableTest.kt of the app): a point of the
// stitched sphere at direction d is shown at K d, so the output direction v samples K^T v. The matrix the pass gets is
// checked as Metal and OpenGL read it (column major), against rotations built here apart from the code under test
// (Rodrigues). The 50 random rotations are those of the C++ test as libstdc++ draws them (the CI's g++): mt19937 seeded
// with 14, its normal distribution (Marsaglia's polar method, two values a draw) and its uniform one over
// generate_canonical, written out below and checked against values printed by the C++ generator.
// Exits with 1 when a check failed.

import Foundation

var failures = 0
var checks = 0

func check(_ ok: Bool, _ what: String) {
  checks += 1
  if !ok {
    failures += 1
    print("FAILED: \(what)")
  }
}

func near(_ expected: Double, _ actual: Double, _ tolerance: Double, _ what: String) {
  check(abs(expected - actual) <= tolerance, "\(what): expected \(expected), got \(actual)")
}

let degree = 3.14159265358979323846 / 180.0

struct Vec {
  var x: Double
  var y: Double
  var z: Double
}

/// Rodrigues: the rotation by [angle] about [axis], right handed, row major
func rotation(_ axis: Vec, _ angle: Double) -> [Double] {
  let n = (axis.x * axis.x + axis.y * axis.y + axis.z * axis.z).squareRoot()
  let x = axis.x / n
  let y = axis.y / n
  let z = axis.z / n
  let c = cos(angle)
  let s = sin(angle)
  let t = 1 - c
  return [
    t * x * x + c, t * x * y - s * z, t * x * z + s * y,
    t * x * y + s * z, t * y * y + c, t * y * z - s * x,
    t * x * z - s * y, t * y * z + s * x, t * z * z + c,
  ]
}

func quaternion(_ axis: Vec, _ angle: Double) -> [Double] {
  let n = (axis.x * axis.x + axis.y * axis.y + axis.z * axis.z).squareRoot()
  let s = sin(angle / 2) / n
  return [cos(angle / 2), axis.x * s, axis.y * s, axis.z * s]
}

func times(_ m: [Double], _ v: Vec) -> Vec {
  Vec(
    x: m[0] * v.x + m[1] * v.y + m[2] * v.z, y: m[3] * v.x + m[4] * v.y + m[5] * v.z,
    z: m[6] * v.x + m[7] * v.y + m[8] * v.z)
}

func transposeTimes(_ m: [Double], _ v: Vec) -> Vec {
  Vec(
    x: m[0] * v.x + m[3] * v.y + m[6] * v.z, y: m[1] * v.x + m[4] * v.y + m[7] * v.z,
    z: m[2] * v.x + m[5] * v.y + m[8] * v.z)
}

/// What the pass computes, uCorrection * v, with the matrix read column major from [columns] (a Metal float3x3 made
/// from its three columns, as glUniformMatrix3fv with transpose GL_FALSE)
func sample(_ columns: [Float], _ v: Vec) -> Vec {
  let c = columns.map(Double.init)
  return Vec(
    x: c[0] * v.x + c[3] * v.y + c[6] * v.z, y: c[1] * v.x + c[4] * v.y + c[7] * v.z,
    z: c[2] * v.x + c[5] * v.y + c[8] * v.z)
}

func nearVec(_ expected: Vec, _ actual: Vec, _ tolerance: Double, _ what: String) {
  near(expected.x, actual.x, tolerance, what + " x")
  near(expected.y, actual.y, tolerance, what + " y")
  near(expected.z, actual.z, tolerance, what + " z")
}

func tableOf(_ times: [Int64], _ q: [Double]) -> StabilizationTable? {
  let (table, reason) = StabilizationTable.of(timesUs: times, corrections: q)
  check(table != nil, "table refused: \(reason ?? "")")
  return table
}

// MARK: - libstdc++'s generators, as the C++ test draws them with g++

/// std::mt19937
struct MersenneTwister {
  private var state = [UInt32](repeating: 0, count: 624)
  private var index = 624

  init(seed: UInt32) {
    state[0] = seed
    for i in 1..<624 {
      state[i] = 1_812_433_253 &* (state[i - 1] ^ (state[i - 1] >> 30)) &+ UInt32(i)
    }
  }

  mutating func next() -> UInt32 {
    if index >= 624 {
      for k in 0..<624 {
        let y = (state[k] & 0x8000_0000) | (state[(k + 1) % 624] & 0x7fff_ffff)
        state[k] = state[(k + 397) % 624] ^ (y >> 1) ^ ((y & 1) != 0 ? 0x9908_b0df : 0)
      }
      index = 0
    }
    var y = state[index]
    index += 1
    y ^= y >> 11
    y ^= (y << 7) & 0x9d2c_5680
    y ^= (y << 15) & 0xefc6_0000
    y ^= y >> 18
    return y
  }

  /// std::generate_canonical<double, 53>: two draws of 32 bits
  mutating func canonical() -> Double {
    let low = Double(next())
    let high = Double(next())
    let value = (low + high * 4_294_967_296.0) / 18_446_744_073_709_551_616.0
    return value < 1.0 ? value : 1.0.nextDown
  }
}

/// std::normal_distribution<double> of libstdc++ (Marsaglia's polar method, the second value kept for the next draw)
struct Gauss {
  private var saved: Double?

  mutating func draw(_ random: inout MersenneTwister) -> Double {
    if let value = saved {
      saved = nil
      return value
    }
    var x = 0.0
    var y = 0.0
    var r2 = 0.0
    repeat {
      x = 2.0 * random.canonical() - 1.0
      y = 2.0 * random.canonical() - 1.0
      r2 = x * x + y * y
    } while r2 > 1.0 || r2 == 0.0
    let mult = (-2 * log(r2) / r2).squareRoot()
    saved = x * mult
    return y * mult
  }
}

/// std::uniform_real_distribution<double>(-1, 1)
func uniform(_ random: inout MersenneTwister) -> Double {
  random.canonical() * (1.0 - -1.0) + -1.0
}

// MARK: - The checks of stabilization_test.cc

func aPitchedCameraHasItsCentreDrawnBelowTheFront() {
  // The camera looks 10 degrees below the horizon and the target is level: the correction turns about x by -10
  // degrees (y down)
  let k = quaternion(Vec(x: 1, y: 0, z: 0), -10 * degree)
  guard let table = tableOf([0], k) else { return }
  let m = table.sampleMatrixAt(0)
  // The output direction 10 degrees below the front samples the centre of the stitched picture, what the camera
  // looked at
  let below = Vec(x: 0, y: sin(10 * degree), z: cos(10 * degree))
  nearVec(Vec(x: 0, y: 0, z: 1), sample(m, below), 1e-6, "pitched: below samples the centre")
  // The front samples the point 10 degrees above the centre: the horizon
  nearVec(
    Vec(x: 0, y: -sin(10 * degree), z: cos(10 * degree)), sample(m, Vec(x: 0, y: 0, z: 1)), 1e-6,
    "pitched: the front samples the horizon")
}

func aRolledCameraHasItsHorizonDrawnLevel() {
  // Rolled 15 degrees about its forward axis: the world's right is seen at C^T (1, 0, 0), the first row of C
  let roll = quaternion(Vec(x: 0, y: 0, z: 1), 15 * degree)
  let camera = rotation(Vec(x: 0, y: 0, z: 1), 15 * degree)
  let seenRight = Vec(x: camera[0], y: camera[1], z: camera[2])
  guard let table = tableOf([0], roll) else { return }
  let m = table.sampleMatrixAt(0)
  nearVec(seenRight, sample(m, Vec(x: 1, y: 0, z: 0)), 1e-6, "rolled: the right of the view samples the world's right")
}

func anyCorrectionSamplesKTransposeV() {
  var random = MersenneTwister(seed: 14)
  var gauss = Gauss()
  var drawn: [(Vec, Double)] = []
  for n in 0..<50 {
    let axis = Vec(x: gauss.draw(&random), y: gauss.draw(&random), z: gauss.draw(&random))
    let angle = uniform(&random) * 3.14159265358979 * 0.95
    drawn.append((axis, angle))
    let q = quaternion(axis, angle)
    let k = rotation(axis, angle)
    guard let table = tableOf([0], q) else { continue }
    let m = table.sampleMatrixAt(0)
    guard let same = tableOf([0], q.map { -$0 }) else { continue }
    let m2 = same.sampleMatrixAt(0)
    for lon in [-2.5, -1.0, 0.0, 0.7, 2.0] {
      for lat in [-1.2, -0.3, 0.0, 0.5, 1.4] {
        let v = Vec(x: cos(lat) * sin(lon), y: -sin(lat), z: cos(lat) * cos(lon))
        let what = "random \(n)"
        nearVec(transposeTimes(k, v), sample(m, v), 1e-5, what)
        nearVec(transposeTimes(k, v), sample(m2, v), 1e-5, what + ", -q")
        // The point d of the picture this samples is shown at K d = v
        nearVec(v, times(k, sample(m, v)), 1e-5, what + ", K d = v")
      }
    }
  }
  // The rotations of the C++ test, as its generators gave them under libstdc++ (printed with %.17g by the generator of
  // stabilization_test.cc, g++ 13): the first, the second and the last one
  for (n, axis, angle) in [
    (0, Vec(x: 0.22688964478264725, y: 0.60171177421726252, z: -0.99963428018576006), -1.783033124931563),
    (1, Vec(x: -0.38082803641212559, y: -0.69839912179058028, z: -1.0752302180912876), -0.81107260733819642),
    (49, Vec(x: -0.6567534568182295, y: 0.91603452490617132, z: 0.82475781718822905), -2.1165916722527203),
  ] where drawn.count == 50 {
    nearVec(axis, drawn[n].0, 1e-12, "random rotation \(n): the axis of the C++ test")
    near(angle, drawn[n].1, 1e-12, "random rotation \(n): the angle of the C++ test")
  }
}

func aMutatedSignIsCaught() {
  // K instead of K^T: the turn doubles instead of cancelling. The check of anyCorrectionSamplesKTransposeV must tell it
  // apart.
  let q = quaternion(Vec(x: 0, y: 1, z: 0), 20 * degree)
  let k = rotation(Vec(x: 0, y: 1, z: 0), 20 * degree)
  guard let table = tableOf([0], q) else { return }
  let m = table.sampleMatrixAt(0)
  let v = Vec(x: 0, y: 0, z: 1)
  let wrong = times(k, v)
  let right = sample(m, v)
  check(abs(wrong.x - right.x) > 0.5, "K v and K^T v differ by 40 degrees of turn")
}

func aThreeDegreeTurnIsUndone() {
  // The camera turned 3 degrees about y between frame 0 and frame 1 (from the world to its view: a world point w is
  // seen at d = R w); the target keeps the heading, so K = R^-1 and the output direction w samples d
  let r = rotation(Vec(x: 0, y: 1, z: 0), 3 * degree)
  let inverse = quaternion(Vec(x: 0, y: 1, z: 0), -3 * degree)
  let identity: [Double] = [1, 0, 0, 0]
  guard let table = tableOf([0, 33367], identity + inverse) else { return }
  for w in [Vec(x: 0, y: 0, z: 1), Vec(x: 0.6, y: -0.2, z: 0.77), Vec(x: -0.9, y: 0.3, z: -0.3)] {
    var m = table.sampleMatrixAt(33367)
    nearVec(times(r, w), sample(m, w), 1e-6, "turned frame: the world stays")
    m = table.sampleMatrixAt(0)
    nearVec(w, sample(m, w), 1e-7, "frame 0: identity")
  }
}

func theLookupBlendsBetweenFrames() {
  let step: Int64 = 33367
  var times: [Int64] = []
  var q: [Double] = []
  for i in 0..<30 {
    times.append(Int64(i) * step)
    var f = quaternion(Vec(x: 0, y: 1, z: 0), 2.0 * Double(i) * degree)
    // Every other one written as -q: the same rotation, on the other side
    if i % 2 == 1 {
      f = f.map { -$0 }
    }
    q += f
  }
  guard let table = tableOf(times, q) else { return }
  func angleAt(_ t: Int64) -> Double {
    let out = table.quaternionAt(t)
    let sign = out[0] < 0 ? -1.0 : 1.0
    return 2.0 * atan2(sign * out[2], sign * out[0]) / degree
  }
  near(14.0, angleAt(7 * step), 1e-6, "frame 7")
  near(20.5, angleAt(10 * step + step / 4), 1e-3, "a quarter after frame 10")
  near(21.0, angleAt(10 * step + step / 2), 1e-3, "half way, across a sign flip")
  near(0.0, angleAt(-500_000), 1e-9, "before the first frame")
  near(58.0, angleAt(10_000_000), 1e-6, "after the last frame")
}

func tablesThatCannotBeUsedAreRefused() {
  let empty = StabilizationTable.of(timesUs: [], corrections: [])
  check(empty.table == nil && empty.reason == "no frame", "empty")
  check(StabilizationTable.of(timesUs: [0, 1], corrections: [1, 0, 0, 0]).table == nil, "lengths")
  check(StabilizationTable.of(timesUs: [5, 5], corrections: [1, 0, 0, 0, 1, 0, 0, 0]).table == nil, "times not rising")
  check(StabilizationTable.of(timesUs: [0], corrections: [2, 0, 0, 0]).table == nil, "not unit")
  check(StabilizationTable.of(timesUs: [0], corrections: [.nan, 0, 0, 0]).table == nil, "not a number")
}

func theFrameClockFindsTheFrameDrawn() {
  let period = 1.0 / 30.0
  let periodUs: Int64 = 33333
  var clock = StabilizationFrameClock()
  // Before any frame drawn in time, late or not, time-pos as it is (the start)
  near(
    0.0333, clock.frameTime(timePos: 0.0333, target: 1_000_000, now: 1_000_000 + 30000, speed: 1.0, period: period),
    1e-9, "no reference")
  // In time: time-pos
  near(
    1.0, clock.frameTime(timePos: 1.0, target: 2_000_000, now: 2_000_000 + 3000, speed: 1.0, period: period), 1e-9,
    "in time")
  // Frame 31 drawn 30 ms late: mpv handed frame 32 over already
  near(
    1.0 + period,
    clock.frameTime(
      timePos: 1.0 + 2 * period, target: 2_000_000 + periodUs, now: 2_000_000 + periodUs + 30000, speed: 1.0,
      period: period), 1e-9, "late, the next frame handed over")
  // Late, but mpv had not handed the next frame over: time-pos stays
  near(
    1.0 + 2 * period,
    clock.frameTime(
      timePos: 1.0 + 2 * period, target: 2_000_000 + 2 * periodUs, now: 2_000_000 + 2 * periodUs + 26000, speed: 1.0,
      period: period), 1e-9, "late, time-pos still the frame's")
  // A seek: the reference says nothing of the new place
  near(
    12.5,
    clock.frameTime(
      timePos: 12.5, target: 2_000_000 + 3 * periodUs, now: 2_000_000 + 3 * periodUs + 30000, speed: 1.0,
      period: period), 1e-9, "after a seek")
  // No target time: time-pos
  near(3.0, clock.frameTime(timePos: 3.0, target: 0, now: 5_000_000, speed: 1.0, period: period), 1e-9, "no target")
  // Target times in nanoseconds (mpv 0.41), at speed 1.5
  var fast = StabilizationFrameClock()
  near(
    4.0, fast.frameTime(timePos: 4.0, target: 9_000_000_000, now: 9_000_500, speed: 1.5, period: period), 1e-9,
    "ns, in time")
  // Frame period on the wall clock: 22.2 ms; 20 ms late, the next one handed over
  near(
    4.0 + period,
    fast.frameTime(
      timePos: 4.0 + 2 * period, target: 9_000_000_000 + 22_222_000, now: 9_022_222 + 20000, speed: 1.5,
      period: period), 1e-9, "ns, late at speed 1.5")
  fast.reset()
  near(
    5.0, fast.frameTime(timePos: 5.0, target: 9_100_000_000, now: 9_100_000 + 30000, speed: 1.5, period: period), 1e-9,
    "reset: no reference")
}

aPitchedCameraHasItsCentreDrawnBelowTheFront()
aRolledCameraHasItsHorizonDrawnLevel()
anyCorrectionSamplesKTransposeV()
aMutatedSignIsCaught()
aThreeDegreeTurnIsUndone()
theLookupBlendsBetweenFrames()
tablesThatCannotBeUsedAreRefused()
theFrameClockFindsTheFrameDrawn()
let portChecks = checks
let portFailures = failures
print("the checks of stabilization_test.cc: \(portChecks) checks, \(portFailures) failed")

// MARK: - One player's stabilisation on macOS (SpatialMetalStabilization), with fake times of mpv

/// mpv as the fake reads see it: time-pos, container-fps, the next frame's target time (0: no NEXT_FRAME_INFO, as a
/// render context may give none), mpv's clock and the speed; and how many times each was read
final class FakeMpv {
  var timePos: Double? = 0
  var fps: Double? = 30
  var target: Int64 = 0
  var now: Int64 = 1_000_000
  var speed: Double? = 1
  var reads: [String: Int] = [:]

  var stabilizationReads: StabilizationReads {
    StabilizationReads(
      timePos: { self.reads["time-pos", default: 0] += 1; return self.timePos },
      containerFps: { self.reads["container-fps", default: 0] += 1; return self.fps },
      targetTime: { self.reads["target", default: 0] += 1; return self.target },
      now: { self.reads["now", default: 0] += 1; return self.now },
      speed: { self.reads["speed", default: 0] += 1; return self.speed })
  }
}

/// A table that turns about y (down) by [degreesPerFrame] each frame of [frames], at 30 frames a second
func turningTable(frames: Int, degreesPerFrame: Double) -> (times: [Int], corrections: [Double]) {
  var times: [Int] = []
  var corrections: [Double] = []
  for i in 0..<frames {
    times.append(Int((Double(i) * 1e6 / 30).rounded()))
    corrections += quaternion(Vec(x: 0, y: 1, z: 0), -Double(i) * degreesPerFrame * degree)
  }
  return (times, corrections)
}

/// The angle about y of a correction's nine values (column major), in degrees: where the front of the view samples
/// (frame i of [turningTable] turned by -i degrees, so its K^T by +i)
func yawOf(_ columns: [Float]?) -> Double? {
  guard let columns else { return nil }
  let front = sample(columns, Vec(x: 0, y: 0, z: 1))
  return atan2(front.x, front.z) / degree
}

do {
  let (times, corrections) = turningTable(frames: 90, degreesPerFrame: 1)
  // The arguments as the plugin hands them over once unpacked (ProjectionArguments: an Int64List as [Int])
  let arguments: [String: Any] = [
    "handle": NSNumber(value: 1), "enabled": NSNumber(value: true), "table": NSNumber(value: true),
    "timesUs": times, "corrections": corrections,
  ]
  let (change, reason) = StabilizationChange.of(arguments)
  check(
    change?.enabled == true && change?.replaceTable == true && change?.table?.count == 90,
    "SetStabilization's table of 90 frames: \(reason ?? "taken")")
  // Refused as renderer C refuses them, with the reason
  var broken = arguments
  broken["corrections"] = Array(corrections.dropLast())
  let refused = StabilizationChange.of(broken)
  check(refused.change == nil && refused.reason == "359 values for 90 frames", "a table of the wrong length refused: \(refused.reason ?? "taken")")
  broken = arguments
  broken["timesUs"] = [0, 0] + Array(times.dropFirst(2))
  check(StabilizationChange.of(broken).reason == "frame 1 does not follow the one before it", "times that do not rise refused")
  // The switch alone keeps the table; "table" true without times removes it
  let switchOnly = StabilizationChange.of(["enabled": NSNumber(value: false), "table": NSNumber(value: false)])
  check(switchOnly.change?.replaceTable == false && switchOnly.change?.enabled == false, "the switch alone")
  let removal = StabilizationChange.of(["enabled": NSNumber(value: false), "table": NSNumber(value: true)])
  check(removal.change?.replaceTable == true && removal.change?.table == nil, "the table removed")

  let mpv = FakeMpv()
  let stabilization = SpatialMetalStabilization()
  // Nothing stabilises: no read of mpv, no time, no correction
  check(stabilization.newFrame(mpv.stabilizationReads) == -1 && mpv.reads.isEmpty, "off: no call into mpv (\(mpv.reads))")
  check(stabilization.correction() == nil && !stabilization.stabilizing, "off: no correction")
  if let change { stabilization.apply(change) }
  check(stabilization.stabilizing, "on, with a table: stabilising")

  // A frame kept, drawn before the table came (a paused video): time-pos is its time, frame 30's correction
  mpv.timePos = 1.0
  stabilization.frameKept(mpv.stabilizationReads)
  check(stabilization.frameTime == 1.0, "the frame kept takes time-pos: \(stabilization.frameTime)")
  near(30, yawOf(stabilization.correction()) ?? 99, 1e-4, "the frame kept at 1 s gets frame 30's correction")

  // No target time (a software render context without NEXT_FRAME_INFO): time-pos as it is, frame by frame
  mpv.reads = [:]
  for frame in 31..<40 {
    mpv.timePos = Double(frame) / 30
    mpv.now += 33333
    let time = stabilization.newFrame(mpv.stabilizationReads)
    near(Double(frame) / 30, time, 1e-12, "no target time: time-pos, frame \(frame)")
    near(Double(frame), yawOf(stabilization.correction()) ?? 99, 1e-3, "no target time: frame \(frame)'s correction")
  }
  check(mpv.reads["container-fps"] == 1, "the frame period read once: \(mpv.reads["container-fps"] ?? 0)")
  let untimed = stabilization.takeClockCounts()
  check(untimed.frames == 9 && untimed.targets == 0, "9 frames timed, none with a target time: \(untimed)")
  // A redraw of a frame whose time is known reads nothing of mpv
  mpv.reads = [:]
  stabilization.frameKept(mpv.stabilizationReads)
  check(mpv.reads.isEmpty && stabilization.frameTime == 39.0 / 30, "a redraw keeps the frame's time")

  // With target times: in time, time-pos; drawn late after mpv handed the next frame over, the frame before
  let base: Int64 = 50_000_000
  mpv.target = base
  mpv.now = base + 3000
  mpv.timePos = 40.0 / 30
  near(40.0 / 30, stabilization.newFrame(mpv.stabilizationReads), 1e-12, "in time: time-pos")
  mpv.target = base + 33333
  mpv.now = base + 33333 + 30000
  mpv.timePos = 42.0 / 30
  near(41.0 / 30, stabilization.newFrame(mpv.stabilizationReads), 1e-9, "late: the frame drawn, not the one handed over")
  near(41, yawOf(stabilization.correction()) ?? 99, 1e-3, "late: frame 41's correction")
  // Target times in nanoseconds, as mpv 0.41 gives them
  mpv.target = (base + 2 * 33333) * 1000
  mpv.now = base + 2 * 33333 + 2000
  mpv.timePos = 43.0 / 30
  near(43.0 / 30, stabilization.newFrame(mpv.stabilizationReads), 1e-12, "a target in nanoseconds, in time")
  let timed = stabilization.takeClockCounts()
  check(timed.frames == 3 && timed.targets == 3, "3 frames timed with their target time: \(timed)")

  // The switch off: no correction, the table kept; on again: the same table
  stabilization.apply(StabilizationChange(enabled: false, replaceTable: false, table: nil))
  check(stabilization.correction() == nil && !stabilization.stabilizing, "the switch off: no correction")
  mpv.reads = [:]
  check(stabilization.newFrame(mpv.stabilizationReads) == -1 && mpv.reads.isEmpty, "the switch off: no read of mpv")
  stabilization.apply(StabilizationChange(enabled: true, replaceTable: false, table: nil))
  mpv.timePos = 45.0 / 30
  stabilization.frameKept(mpv.stabilizationReads)
  near(45, yawOf(stabilization.correction()) ?? 99, 1e-3, "on again: the table kept")
  // No time-pos (nothing loaded): no time, no correction
  mpv.timePos = nil
  check(stabilization.newFrame(mpv.stabilizationReads) == -1 && stabilization.correction() == nil, "no time-pos: no correction")
  // The table removed: nothing stabilises
  stabilization.apply(StabilizationChange(enabled: true, replaceTable: true, table: nil))
  check(!stabilization.stabilizing && stabilization.correction() == nil, "the table removed: nothing stabilises")
}

print("\(checks) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
