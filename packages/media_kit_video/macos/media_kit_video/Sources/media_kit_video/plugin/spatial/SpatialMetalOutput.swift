// Immuch360 (IMMUCH360-NOTE.md, patches 18, 20, 22 and 23): the Spatial 2.5D passes of one player on macOS, or renderer
// C's 360 view (a setup made by Setup.projection(from:) from SetProjection's arguments: the viewport pass alone for an
// equirectangular frame, the Metal port of renderer C's stitches for the raw frame of a 360 camera, turned by the
// correction of the frame drawn while the player stabilises: SpatialMetalStabilization).
//
// mpv draws each frame at the frame size chosen here (the video's shape, capped as the setup asks) into the pixel
// buffers of TextureHW (OpenGL) or TextureSW (software); this object reads the newest one as a Metal texture
// (CVMetalTextureCache: the buffers are IOSurfaces, so no copy; a buffer that is none is copied, and the stats count
// it in copiedFrames) and draws the view at the viewpoint into one of its
// own three pixel buffers, which Flutter then shows. A redraw (a new viewpoint, the view of a 360 video, the
// disparity map shown) draws the frame kept again, without mpv. The viewpoint, the view and the debug switch are set
// from the platform thread and read at the next draw on the worker thread of the video output; everything else runs
// on that worker. No FlutterMacOS here, so that the test of the passes builds this file with swiftc alone.

import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore

@available(macOS 10.15, *)
final class SpatialMetalOutput {
  /// SpatialSetup of lib/src/spatial_output.dart
  struct Setup: Equatable {
    var layout: SpatialMetalLayout = .sideBySide
    var equirect = false
    var halfSphere = false
    var quality: SpatialMetalQuality = .medium
    var adaptive = true
    var maxFrameWidth = 3840
    var maxFramePixels = 3840 * 2160
    var outputWidth = 1
    var outputHeight = 1
    var maxOutputHeight = 1440
    /// Immuch360 (IMMUCH360-NOTE.md, patch 20): renderer C's 360 view (VideoOutputManager.SetProjection, kind 0), the
    /// viewport alone on [eye] covering [crop] of the sphere, no Spatial pass
    var projection = false
    var eye = SpatialMetalRenderer.wholeFrame
    var crop = SpatialMetalRenderer.wholeFrame
    /// Immuch360, patch 22: renderer C's stitch of a raw 360 frame (SetProjection's kinds 1 and 2), nil for kind 0
    var stitch: SpatialMetalStitch?

    /// The setup of renderer C's SetProjection (ProjectionSetup.toArguments of lib/src/projection_output.dart): kind
    /// 0, an equirectangular frame, and the stitches of the raw 360 cameras (kind 1, a fisheye pair; kind 2, the EAC
    /// pair of a GoPro: their streams in the frame, those decoded, and the uniforms of the lenses or faces by name)
    /// are drawn here; the flat film of the headset view (kind 4) and two players for one raw file are not, and give
    /// the reason instead. Lists come as [Double] (the plugin unpacks Flutter's typed lists first, by their element
    /// type), [Int] or [NSNumber].
    static func projection(from arguments: [String: Any]) -> (setup: Setup?, reason: String?) {
      func int(_ key: String, _ fallback: Int) -> Int {
        if let number = arguments[key] as? NSNumber { return number.intValue }
        if let text = arguments[key] as? String, let value = Int(text) { return value }
        return fallback
      }
      func rect(_ key: String) -> SIMD4<Float>? {
        guard let values = numbers(arguments[key]), values.count == 4, values.allSatisfy({ $0.isFinite }),
          values[2] > 0, values[3] > 0
        else { return nil }
        return SIMD4<Float>(Float(values[0]), Float(values[1]), Float(values[2]), Float(values[3]))
      }
      let kind = int("kind", 0)
      guard kind == 0 || kind == 1 || kind == 2 else {
        let name = [4: "a flat film"][kind] ?? "kind \(kind)"
        return (nil, "not on this system yet: \(name) is drawn on Windows and Linux")
      }
      if (arguments["partnerStream"] as? NSNumber)?.boolValue == true || (arguments["secondary"] as? NSNumber)?.boolValue == true {
        return (nil, "not on this system yet: two players for one raw file")
      }
      var setup = Setup()
      setup.projection = true
      setup.layout = .none
      setup.equirect = kind == 0
      setup.halfSphere = false
      if kind != 0 {
        // Renderer C's ProjectionSetup: the streams side by side in the frame, which are decoded (one lens mode), and
        // the uniforms by name; a value that is no finite number is left out, as a list of the wrong size is
        var uniforms: [String: [Float]] = [:]
        for (name, value) in (arguments["uniforms"] as? [String: Any]) ?? [:] {
          if let values = numbers(value), values.allSatisfy({ $0.isFinite }) {
            uniforms[name] = values.map { Float($0) }
          }
        }
        let enabled = numbers(arguments["streamsEnabled"]) ?? [1, 1]
        setup.stitch = SpatialMetalStitch(
          kind: kind,
          tracks: max(1, int("tracks", 1)),
          enabled: SIMD2<Float>(
            Float(enabled.count > 0 ? enabled[0] : 1), Float(enabled.count > 1 ? enabled[1] : 1)),
          uniforms: uniforms)
      }
      setup.quality = .low
      setup.adaptive = false
      setup.eye = rect("eye") ?? SpatialMetalRenderer.wholeFrame
      setup.crop = rect("crop") ?? SpatialMetalRenderer.wholeFrame
      setup.maxFrameWidth = max(16, int("maxFrameWidth", 2880))
      setup.maxFramePixels = max(256, int("maxFramePixels", 2880 * 1440))
      setup.outputWidth = max(1, int("outputWidth", 1))
      setup.outputHeight = max(1, int("outputHeight", 1))
      setup.maxOutputHeight = max(2, int("maxOutputHeight", 1440))
      return (setup, nil)
    }

    /// A list of numbers as SetProjection's arguments hold it once unpacked: [Double], [Int] or [NSNumber]
    static func numbers(_ value: Any?) -> [Double]? {
      if let doubles = value as? [Double] { return doubles }
      if let whole = value as? [Int] { return whole.map(Double.init) }
      if let floats = value as? [Float] { return floats.map(Double.init) }
      if let numbers = value as? [NSNumber] { return numbers.map { $0.doubleValue } }
      return nil
    }

    /// The arguments of VideoOutputManager.SetSpatial
    static func from(_ arguments: [String: Any]) -> Setup {
      func int(_ key: String, _ fallback: Int) -> Int {
        if let number = arguments[key] as? NSNumber { return number.intValue }
        if let text = arguments[key] as? String, let value = Int(text) { return value }
        return fallback
      }
      func bool(_ key: String, _ fallback: Bool) -> Bool {
        (arguments[key] as? NSNumber)?.boolValue ?? fallback
      }
      var setup = Setup()
      setup.layout = SpatialMetalLayout(rawValue: min(max(int("layout", 0), 0), 4)) ?? .sideBySide
      setup.equirect = int("projection", 0) == 1
      setup.halfSphere = bool("halfSphere", false)
      setup.quality = SpatialMetalQuality(rawValue: min(max(int("quality", 1), 0), 2)) ?? .medium
      setup.adaptive = bool("adaptive", true)
      setup.maxFrameWidth = max(16, int("maxFrameWidth", 3840))
      setup.maxFramePixels = max(256, int("maxFramePixels", 3840 * 2160))
      setup.outputWidth = max(1, int("outputWidth", 1))
      setup.outputHeight = max(1, int("outputHeight", 1))
      setup.maxOutputHeight = max(2, int("maxOutputHeight", 1440))
      return setup
    }
  }

  private(set) var setup: Setup
  let renderer: SpatialMetalRenderer
  private let device: MTLDevice
  /// Immuch360, patch 22: the widest side of a texture this device takes (16384 on the Apple GPUs of family 3 and
  /// later and on the Mac family 2, else 8192): mpv's frame is never drawn wider, so a frame too wide for the device
  /// (two 5.7K streams stacked are 11,520 pixels) comes smaller rather than black
  let maxTextureSide: Int
  private let textureCache: CVMetalTextureCache?

  // The three output buffers, drawn in turn; [current] is the one Flutter shows
  private var outputs: [CVPixelBuffer] = []
  private var outputSize = CGSize.zero
  private var nextOutput = 0
  private(set) var current: CVPixelBuffer?
  // A frame that is no IOSurface is copied into this texture
  private var uploadTexture: MTLTexture?
  /// How mpv hands its frames over ("TextureHW": OpenGL into IOSurfaces; "TextureSW": its software renderer), for the
  /// stats; set by the video output
  var frameSource = ""
  /// Immuch360, patch 23: the stabilisation of the video output's player (its switch, its table and the time of the
  /// frame kept), whose correction a stitch draws with; set by the video output
  var stabilization: SpatialMetalStabilization?
  // Views of a stitch drawn with a correction since the previous stats, read and written under the lock
  private var stabilizedFrames = 0
  // Frames copied through [uploadTexture] since the previous stats (0 when every frame is an IOSurface), read and
  // written under the lock
  private var copiedFrames = 0
  // Whether the disparity settled on the frame shown since mpv last drew one
  private var settled = false

  // Set from the platform thread
  private let lock = NSLock()
  private var requestedViewpoint: Float = 0.5
  private var view = (yaw: Float(0), pitch: Float(0), fov: Float(90), sharp: true)
  private var debug = false
  private var probeRequested = false

  // The figures since the previous stats, read on the platform thread
  private var frames = 0
  private var redraws = 0
  private var failed = 0
  private var frameMs: [Double] = []
  private var redrawMs: [Double] = []
  private var counters = SpatialMetalCounters()
  private var lastDrawnViewpoint: Float = 0.5
  private var drawnSize = (width: 0, height: 0)
  private var frameSize = (width: 0, height: 0)
  private var probe: [UInt32]?
  private var probeRow: [UInt32]?

  /// The passes for [setup], or why they cannot run on this Mac
  static func make(setup: Setup, viewpoint: Float?) -> (SpatialMetalOutput?, String) {
    guard let device = MTLCreateSystemDefaultDevice() else {
      return (nil, "Metal: no device")
    }
    let (made, reason) = SpatialMetalRenderer.make(device: device, projectionOnly: setup.projection)
    guard let renderer = made else {
      return (nil, reason)
    }
    let output = SpatialMetalOutput(device: device, renderer: renderer, setup: setup)
    if let problem = output.prepare() {
      return (nil, problem)
    }
    if let viewpoint {
      output.setViewpoint(viewpoint)
    }
    return (output, reason)
  }

  /// Makes what the setup draws with when it is not made yet (the pipeline of a stitch): nil when ready, else why not
  func prepare() -> String? {
    guard let stitch = setup.stitch else { return nil }
    return renderer.prepareStitch(kind: stitch.kind)
  }

  /// The widest side of a 2D texture [device] takes
  static func widestTextureSide(of device: MTLDevice) -> Int {
    if #available(macOS 10.15, *), device.supportsFamily(.apple3) || device.supportsFamily(.mac2) {
      return 16384
    }
    return 8192
  }

  private init(device: MTLDevice, renderer: SpatialMetalRenderer, setup: Setup) {
    self.device = device
    self.renderer = renderer
    self.setup = setup
    maxTextureSide = Self.widestTextureSide(of: device)
    var cache: CVMetalTextureCache?
    if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) != kCVReturnSuccess {
      cache = nil
    }
    textureCache = cache
    apply(setup)
    renderer.quality = setup.quality
  }

  /// A new setup of the same passes (the layout, the projection, the tier, the box): nothing of mpv changes
  func apply(_ newSetup: Setup) {
    if newSetup.layout != setup.layout || newSetup.equirect != setup.equirect
      || newSetup.halfSphere != setup.halfSphere || newSetup.eye != setup.eye || newSetup.crop != setup.crop
      || newSetup.stitch != setup.stitch
    {
      settled = false
    }
    if newSetup.quality != setup.quality || newSetup.adaptive != setup.adaptive {
      renderer.quality = newSetup.quality
    }
    setup = newSetup
    renderer.layout = newSetup.layout
    renderer.equirect = newSetup.equirect
    renderer.eye = newSetup.eye
    renderer.crop = newSetup.projection
      ? newSetup.crop
      : (newSetup.halfSphere ? SpatialMetalRenderer.halfSphereCrop : SpatialMetalRenderer.wholeFrame)
    renderer.adaptiveQuality = newSetup.adaptive
    renderer.stitch = newSetup.stitch
  }

  // MARK: - From the platform thread

  func setViewpoint(_ viewpoint: Float) {
    locked { requestedViewpoint = min(max(viewpoint, 0), 1) }
  }

  var viewpoint: Float { locked { requestedViewpoint } }

  /// The view; [sharp] while it rests (renderer C's SetView sends it; the Spatial page does not, and gets true)
  func setView(yaw: Float, pitch: Float, fov: Float, sharp: Bool = true) {
    locked { view = (yaw, pitch, fov, sharp) }
  }

  func setDebug(_ disparityMap: Bool) {
    locked { debug = disparityMap }
  }

  // MARK: - Sizes

  /// The size mpv draws the frame at: the video's shape, at most [Setup.maxFrameWidth] wide and
  /// [Setup.maxFramePixels] pixels, and no side longer than the device takes ([maxTextureSide], as renderer C caps its
  /// intermediate texture at GL_MAX_TEXTURE_SIZE), even
  func frameSize(video: CGSize) -> CGSize {
    let width = Double(video.width)
    let height = Double(video.height)
    guard width >= 1, height >= 1 else { return .zero }
    let scale = min(
      1,
      Double(setup.maxFrameWidth) / width,
      (Double(setup.maxFramePixels) / (width * height)).squareRoot(),
      Double(maxTextureSide) / max(width, height)
    )
    return CGSize(width: Self.even(width * scale), height: Self.even(height * scale))
  }

  /// The size of the output for a frame of [frame]: a flat video takes the shape of one eye as it is seen, inside the
  /// box of the setup; an equirectangular one and a stitch the box. At most [Setup.maxOutputHeight] lines, the shape
  /// kept.
  func outputSize(frame: CGSize) -> CGSize {
    var boxWidth = Double(setup.outputWidth)
    var boxHeight = Double(setup.outputHeight)
    if boxHeight > Double(setup.maxOutputHeight) {
      boxWidth *= Double(setup.maxOutputHeight) / boxHeight
      boxHeight = Double(setup.maxOutputHeight)
    }
    if setup.equirect || setup.stitch != nil || frame.width < 1 || frame.height < 1 {
      return CGSize(width: Self.even(boxWidth), height: Self.even(boxHeight))
    }
    let eyes = SpatialMetalRenderer.eyeRects(for: setup.layout)
    let aspect = Double(
      SpatialMetalRenderer.displayAspect(
        frameWidth: Float(frame.width),
        frameHeight: Float(frame.height),
        rect: eyes.left,
        layout: setup.layout
      ))
    var width = boxWidth
    var height = boxWidth / aspect
    if height > boxHeight {
      height = boxHeight
      width = boxHeight * aspect
    }
    return CGSize(width: Self.even(width), height: Self.even(height))
  }

  private static func even(_ value: Double) -> Double {
    let rounded = Int(value.rounded())
    return Double(max(2, rounded + rounded % 2))
  }

  // MARK: - Drawing, on the worker

  /// Draws [source], the newest frame of mpv ([newFrame]) or the frame kept again, into the next output buffer of
  /// [size], which becomes [current]. False when nothing could be drawn.
  @discardableResult
  func draw(source: CVPixelBuffer, size: CGSize, newFrame: Bool) -> Bool {
    let start = CACurrentMediaTime()
    let (viewpoint, view, debug, probeWanted) = locked {
      (requestedViewpoint, self.view, self.debug, probeRequested)
    }
    renderer.viewpoint = viewpoint
    renderer.yawDegrees = view.yaw
    renderer.pitchDegrees = view.pitch
    renderer.fovDegrees = view.fov
    renderer.sharp = view.sharp
    renderer.showDisparity = debug
    // Patch 23: the correction of the frame drawn, for a stitch (renderer C corrects the stitches only)
    let correction = setup.stitch != nil ? stabilization?.correction() : nil
    renderer.correction = correction
    if newFrame {
      settled = false
    }
    let settle = newFrame || settled ? 0 : 3
    var drawn = false
    var output: CVPixelBuffer?
    var copied = 0
    if let input = texture(of: source), let target = nextOutputBuffer(size: size),
      let targetTexture = texture(of: target)
    {
      copied = (input.copied ? 1 : 0) + (targetTexture.copied ? 1 : 0)
      drawn = renderer.draw(source: input.texture, target: targetTexture.texture, newFrame: newFrame, settle: settle)
      withExtendedLifetime(input.keep) {}
      withExtendedLifetime(targetTexture.keep) {}
      output = target
    }
    if !newFrame && drawn {
      settled = true
    }
    var probePixels: [UInt32]?
    var row: [UInt32]?
    if drawn, probeWanted, let output {
      let read = Self.readProbe(output)
      probePixels = read.0
      row = read.1
    }
    if drawn {
      current = output
    }
    let milliseconds = (CACurrentMediaTime() - start) * 1000
    let taken = renderer.takeCounters()
    locked {
      if drawn {
        if newFrame {
          frames += 1
          Self.keep(&frameMs, milliseconds)
        } else {
          redraws += 1
          Self.keep(&redrawMs, milliseconds)
        }
        lastDrawnViewpoint = viewpoint
        drawnSize = (Int(size.width), Int(size.height))
        if correction != nil {
          stabilizedFrames += 1
        }
      } else {
        failed += 1
      }
      frameSize = (CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source))
      copiedFrames += copied
      counters.draws += taken.draws
      counters.disparityRuns += taken.disparityRuns
      counters.settleRuns += taken.settleRuns
      counters.qualityChanges += taken.qualityChanges
      if let probePixels {
        probe = probePixels
        probeRow = row
        probeRequested = false
      }
    }
    return drawn
  }

  /// A Metal view of [buffer], with what must stay alive while the GPU reads it, and whether its pixels were copied
  private func texture(of buffer: CVPixelBuffer) -> (texture: MTLTexture, keep: AnyObject?, copied: Bool)? {
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0 else { return nil }
    if let textureCache {
      var made: CVMetalTexture?
      let status = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault,
        textureCache,
        buffer,
        nil,
        SpatialMetalRenderer.pixelFormat,
        width,
        height,
        0,
        &made
      )
      if status == kCVReturnSuccess, let made, let texture = CVMetalTextureGetTexture(made) {
        return (texture, made, false)
      }
    }
    // Not an IOSurface: a copy of its pixels (an output buffer is always one)
    if uploadTexture?.width != width || uploadTexture?.height != height {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: SpatialMetalRenderer.pixelFormat,
        width: width,
        height: height,
        mipmapped: false
      )
      descriptor.usage = [.shaderRead]
      descriptor.storageMode = .managed
      uploadTexture = device.makeTexture(descriptor: descriptor)
    }
    guard let uploadTexture else { return nil }
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    uploadTexture.replace(
      region: MTLRegionMake2D(0, 0, width, height),
      mipmapLevel: 0,
      withBytes: base,
      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)
    )
    return (uploadTexture, nil, true)
  }

  /// The next of the three output buffers, made again at a new size
  private func nextOutputBuffer(size: CGSize) -> CVPixelBuffer? {
    if size != outputSize || outputs.count != 3 {
      outputs = []
      current = nil
      outputSize = size
      for _ in 0..<3 {
        guard let buffer = Self.makePixelBuffer(width: Int(size.width), height: Int(size.height)) else {
          outputs = []
          return nil
        }
        outputs.append(buffer)
      }
      if let textureCache {
        CVMetalTextureCacheFlush(textureCache, 0)
      }
    }
    nextOutput = (nextOutput + 1) % outputs.count
    return outputs[nextOutput]
  }

  static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    guard width > 0, height > 0 else { return nil }
    let attributes: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
    ]
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attributes as CFDictionary,
      &buffer
    )
    return status == kCVReturnSuccess ? buffer : nil
  }

  /// Five pixels at renderer C's places and the middle row, as 0xAABBGGRR. Renderer C reads its rows with
  /// glReadPixels from the first row of its output, which is the top of the view (patch 20: the rows of patch 18 were
  /// counted from the bottom, which swapped the top and the bottom points)
  static func readProbe(_ buffer: CVPixelBuffer) -> ([UInt32], [UInt32]) {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return ([], []) }
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    func pixel(_ x: Int, _ y: Int) -> UInt32 {
      let row = min(max(y, 0), height - 1)
      let column = min(max(x, 0), width - 1)
      let at = bytes + row * stride + column * 4
      // BGRA in memory
      return UInt32(at[2]) | UInt32(at[1]) << 8 | UInt32(at[0]) << 16 | UInt32(at[3]) << 24
    }
    let points = [
      (width / 2, height / 2),
      (width / 2, height / 8),
      (width / 2, height - height / 8 - 1),
      (width / 8, height / 2),
      (width - width / 8 - 1, height / 2),
    ]
    let five = points.map { pixel($0.0, $0.1) }
    let middle = (0..<width).map { pixel($0, height / 2) }
    return (five, middle)
  }

  // MARK: - The figures

  /// The maps of ProjectionStats and SpatialStats of lib/src, the counters taken; [probe] asks for the pixels of the
  /// next draw
  func stats(probe wanted: Bool) -> [String: Any] {
    let (stereo, quality, renderFps, disparityFps, gpuMs, mapSize, error, deviceName) = (
      renderer.stereo, renderer.quality.rawValue, renderer.renderFps, renderer.disparityFps, renderer.gpuMs,
      renderer.mapSize, renderer.error, renderer.deviceName
    )
    let texelsPerPixel = renderer.texelsPerPixel
    let stabilizing = stabilization?.stabilizing ?? false
    let frameTime = stabilization?.frameTime ?? -1
    let clockCounts = stabilization?.takeClockCounts() ?? (frames: 0, targets: 0)
    return locked {
      var map: [String: Any] = [
        "enabled": true,
        "frames": frames,
        "redraws": redraws,
        "failed": failed,
        "frameMs": frameMs,
        "redrawMs": redrawMs,
        "lockedMs": [Double](),
        "frameWidth": frameSize.width,
        "frameHeight": frameSize.height,
        "outputWidth": Int(outputSize.width),
        "outputHeight": Int(outputSize.height),
        "error": error,
        "glRenderer": "Metal (\(deviceName))",
        "spatial": true,
        "stereo": stereo,
        "quality": quality,
        "renderFps": renderFps,
        "disparityFps": disparityFps,
        "renderMs": gpuMs,
        "disparityWidth": mapSize.width,
        "disparityHeight": mapSize.height,
        "eyeWidth": eyeSize().width,
        "eyeHeight": eyeSize().height,
        "viewpoint": Double(lastDrawnViewpoint),
        "requestedViewpoint": Double(requestedViewpoint),
        "gpuTimer": true,
        "halfFloatMaps": true,
        "spatialDraws": counters.draws,
        "disparityRuns": counters.disparityRuns,
        "settleRuns": counters.settleRuns,
        "qualityChanges": counters.qualityChanges,
        "drawnWidth": drawnSize.width,
        "drawnHeight": drawnSize.height,
        "showDisparity": debug,
        // Immuch360, patch 20: renderer C's 360 view, the way mpv's frames come, and the frames copied on their way
        "projection": setup.projection,
        // Immuch360, patch 22: renderer C's kind drawn (0 an equirectangular frame, 1 and 2 the stitches)
        "kind": setup.stitch?.kind ?? 0,
        "frameSource": frameSource,
        "copiedFrames": copiedFrames,
        "texelsPerPixel": Double(texelsPerPixel),
        "sharp": view.sharp,
        // Immuch360, patch 23: the stabilisation, in renderer C's shape (patch 14): the views drawn with a correction
        // since the previous stats, the time of the frame kept (-1 when unknown or when nothing stabilises), whether a
        // correction applies
        "stabilizedFrames": stabilizedFrames,
        "frameTime": frameTime,
        "stabilizing": stabilizing,
        // macOS only: the new frames timed by the frame clock since the previous stats, and those of them mpv gave a
        // target time with (MPV_RENDER_PARAM_NEXT_FRAME_INFO; without it the clock keeps time-pos)
        "clockFrames": clockCounts.frames,
        "clockTargets": clockCounts.targets,
      ]
      if let probe {
        map["probe"] = probe.map { Int($0) }
        self.probe = nil
      }
      if let probeRow {
        map["probeRow"] = probeRow.map { Int($0) }
        self.probeRow = nil
      }
      frames = 0
      redraws = 0
      failed = 0
      frameMs = []
      redrawMs = []
      copiedFrames = 0
      stabilizedFrames = 0
      counters = SpatialMetalCounters()
      if wanted {
        probeRequested = true
      }
      return map
    }
  }

  /// The eye in the frame mpv draws, in pixels (the view of each eye for an equirectangular video)
  private func eyeSize() -> (width: Int, height: Int) {
    if setup.equirect || setup.stitch != nil {
      return (Int(outputSize.width), Int(outputSize.height))
    }
    let rect = SpatialMetalRenderer.eyeRects(for: setup.layout).left
    return (Int(Float(frameSize.width) * rect.z), Int(Float(frameSize.height) * rect.w))
  }

  private static func keep(_ list: inout [Double], _ value: Double) {
    list.append(value)
    if list.count > 120 {
      list.removeFirst(list.count - 120)
    }
  }

  private func locked<T>(_ block: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return block()
  }
}
