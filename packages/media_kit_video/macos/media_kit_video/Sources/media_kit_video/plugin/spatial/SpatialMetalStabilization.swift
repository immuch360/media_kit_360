// Immuch360 (IMMUCH360-NOTE.md, patch 23): the stabilisation of one player on macOS, what renderer C's LinuxProjection
// keeps for it on Linux (patch 19, linux/projection_output.cc: SetStabilization, ReadFrameTime, KnowTimeOfFrameKept,
// CorrectionAt). VideoOutputManager.SetStabilization sets the switch and the table from the platform thread; the video
// output's worker gives the time of each new frame mpv draws (time-pos, the file's frame period from container-fps,
// the frame's target time of MPV_RENDER_PARAM_NEXT_FRAME_INFO and mpv's clock, through [StabilizationReads]) and the
// Metal output takes the correction of the frame it draws, its uCorrection. The output's video and table outlive a
// Metal output (a Spatial setup, a projection off and on again): this object belongs to the video output.
//
// No Metal, mpv or FlutterMacOS here: the test builds this file with swiftc and gives fake times.

import Foundation

/// What is read of mpv when it has a frame: closures, so that a test gives its own times. Nil, or 0 for the target
/// time, when mpv gives none.
struct StabilizationReads {
  /// mpv's time-pos, in seconds
  var timePos: () -> Double?
  /// mpv's container-fps
  var containerFps: () -> Double?
  /// The target time of the next frame (mpv_render_context_get_info, MPV_RENDER_PARAM_NEXT_FRAME_INFO), 0 for none
  var targetTime: () -> Int64
  /// mpv_get_time_us
  var now: () -> Int64
  /// mpv's speed
  var speed: () -> Double?
}

/// What SetStabilization asks: the switch, and whether the table is replaced (by [table], nil removes it)
struct StabilizationChange {
  var enabled: Bool
  var replaceTable: Bool
  var table: StabilizationTable?

  /// The arguments of VideoOutputManager.SetStabilization once unpacked (ProjectionArguments: timesUs as [Int],
  /// corrections as [Double]): nil with the reason of a table that cannot be used, as renderer C refuses it. A call
  /// with "table" true and no times removes the table.
  static func of(_ arguments: [String: Any]) -> (change: StabilizationChange?, reason: String?) {
    let enabled = (arguments["enabled"] as? NSNumber)?.boolValue ?? false
    let replace = (arguments["table"] as? NSNumber)?.boolValue ?? false
    guard replace else {
      return (StabilizationChange(enabled: enabled, replaceTable: false, table: nil), nil)
    }
    let times = numbers(arguments["timesUs"]) ?? []
    if times.isEmpty {
      return (StabilizationChange(enabled: enabled, replaceTable: true, table: nil), nil)
    }
    let corrections = numbers(arguments["corrections"]) ?? []
    guard times.allSatisfy({ $0.isFinite && abs($0) < 9.0e18 }) else {
      return (nil, "a frame time that is no time")
    }
    let (table, reason) = StabilizationTable.of(timesUs: times.map { Int64($0) }, corrections: corrections)
    guard let table else {
      return (nil, reason ?? "no table")
    }
    return (StabilizationChange(enabled: enabled, replaceTable: true, table: table), nil)
  }

  /// A list of numbers as the arguments hold it once unpacked: [Double], [Int], [Int64] or [NSNumber]
  static func numbers(_ value: Any?) -> [Double]? {
    if let doubles = value as? [Double] { return doubles }
    if let whole = value as? [Int] { return whole.map(Double.init) }
    if let long = value as? [Int64] { return long.map(Double.init) }
    if let numbers = value as? [NSNumber] { return numbers.map { $0.doubleValue } }
    return nil
  }
}

final class SpatialMetalStabilization {
  private let lock = NSLock()
  private var enabled = false
  private var table: StabilizationTable?
  private var clock = StabilizationFrameClock()
  // The file's frame duration in seconds, 0 until container-fps gave it (read at most 50 times)
  private var framePeriod = 0.0
  private var framePeriodReads = 0
  // The time in seconds of the frame mpv drew last, which a redraw shows again; -1 when unknown
  private var keptFrameTime = -1.0
  // The new frames timed since the stats last took them, and those of them mpv gave a target time with (the frame clock
  // of a render context without MPV_RENDER_PARAM_NEXT_FRAME_INFO keeps time-pos)
  private var timedFrames = 0
  private var targetTimes = 0

  /// SetStabilization: the switch, and the table when [StabilizationChange.replaceTable]. A new table is a new video's:
  /// its frame period is read again.
  func apply(_ change: StabilizationChange) {
    locked { () -> Void in
      enabled = change.enabled
      if change.replaceTable {
        table = change.table
        framePeriod = 0
        framePeriodReads = 0
      }
    }
  }

  /// On, with a table: the frames drawn are corrected
  var stabilizing: Bool { locked { enabled && table != nil } }

  /// The time in seconds of the frame kept, -1 when unknown or when nothing stabilises
  var frameTime: Double { locked { keptFrameTime } }

  /// mpv is about to draw a new frame (on the worker, before mpv_render_context_render): its time, kept for the draws
  /// of that frame; -1 when nothing stabilises (the reads are then not made, so other videos make no calls into mpv)
  @discardableResult
  func newFrame(_ reads: StabilizationReads) -> Double {
    guard stabilizing else {
      locked { () -> Void in
        clock.reset()
        keptFrameTime = -1
      }
      return -1
    }
    let time = readFrameTime(reads)
    locked { keptFrameTime = time }
    return time
  }

  /// The frame kept is drawn again (a new view, the switch, a probe): a frame drawn before the table came or the switch
  /// went on takes time-pos as its time, the one a paused video shows
  func frameKept(_ reads: StabilizationReads) {
    guard stabilizing, frameTime < 0, let timePos = reads.timePos() else { return }
    locked { keptFrameTime = timePos }
  }

  /// The correction of the frame kept, uCorrection's nine values column major; nil when none applies
  func correction() -> [Float]? {
    let (table, time) = locked { (enabled ? self.table : nil, keptFrameTime) }
    guard let table, time >= 0 else { return nil }
    return table.sampleMatrixAt(Int64((time * 1e6).rounded()))
  }

  private func readFrameTime(_ reads: StabilizationReads) -> Double {
    guard let timePos = reads.timePos() else { return -1 }
    var period = locked { framePeriod }
    if period <= 0 {
      let read = locked { () -> Bool in
        guard framePeriodReads < 50 else { return false }
        framePeriodReads += 1
        return true
      }
      if read, let fps = reads.containerFps(), fps > 4, fps < 250 {
        period = 1 / fps
        locked { framePeriod = period }
      }
    }
    if period <= 0 {
      return timePos
    }
    let target = reads.targetTime()
    let now = reads.now()
    let speed = reads.speed() ?? 1
    return locked { () -> Double in
      timedFrames += 1
      targetTimes += target > 0 ? 1 : 0
      return clock.frameTime(timePos: timePos, target: target, now: now, speed: speed, period: period)
    }
  }

  /// The new frames timed with the frame period known since the previous call, and those of them that came with a
  /// target time, for the stats
  func takeClockCounts() -> (frames: Int, targets: Int) {
    locked { () -> (frames: Int, targets: Int) in
      let counts = (frames: timedFrames, targets: targetTimes)
      timedFrames = 0
      targetTimes = 0
      return counts
    }
  }

  private func locked<T>(_ block: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return block()
  }
}
