import CoreGraphics
import CoreVideo
import Foundation

#if SWIFT_PACKAGE
  import Mpv
#endif

#if canImport(Flutter)
  import Flutter
#elseif canImport(FlutterMacOS)
  import FlutterMacOS
#endif

// This class creates and manipulates the different types of FlutterTexture,
// handles resizing, rendering calls, and notify Flutter when a new frame is
// available to render.
//
// To improve the user experience, a worker is used to execute heavy tasks on a
// dedicated thread.
public class VideoOutput: NSObject {
  // Will be called on the main thread
  public typealias TextureUpdateCallback = (Int64, CGSize) -> Void

  private static let isSimulator: Bool = {
    let isSim: Bool
    #if targetEnvironment(simulator)
      isSim = true
    #else
      isSim = false
    #endif
    return isSim
  }()

  private let handle: OpaquePointer
  private let enableHardwareAcceleration: Bool
  private let registry: FlutterTextureRegistry
  private let textureUpdateCallback: TextureUpdateCallback
  private let worker: Worker = .init()
  private var width: Int64?
  private var height: Int64?
  private var texture: ResizableTextureProtocol!
  private var textureId: Int64 = -1
  private var currentSize: CGSize = CGSize.zero
  private var disposed: Bool = false
  // Immuch360 (IMMUCH360-NOTE.md, patch 18): the texture Flutter reads, the output of the Spatial passes while they
  // run, else mpv's frame; the OpenGL texture when there is one (it finishes its frame before Metal reads it); the
  // passes (a SpatialMetalOutput, kept as AnyObject: a stored property cannot have a type of macOS 10.15 here), read
  // and written under spatialLock; the size Flutter was told; whether a redraw of the frame kept is queued
  private let flutterTexture = SpatialSwitchTexture()
  private var hardware: TextureHW?
  private let spatialLock = NSLock()
  private var spatialObject: AnyObject?
  private var reportedSize: CGSize = CGSize.zero
  private var redrawQueued = false
  // Immuch360 (IMMUCH360-NOTE.md, patch 20): how mpv hands its frames over, for the stats of the Metal output
  private var frameSource = "TextureSW"
  // Immuch360 (IMMUCH360-NOTE.md, patch 23): the stabilisation of this player (VideoOutputManager.SetStabilization),
  // kept here so that it outlives a Metal output, as renderer C keeps it in the player's output on Windows and Linux
  private let stabilization = SpatialMetalStabilization()

  init(
    handle: Int64,
    configuration: VideoOutputConfiguration,
    registry: FlutterTextureRegistry,
    textureUpdateCallback: @escaping TextureUpdateCallback
  ) {
    let handle = OpaquePointer(bitPattern: Int(handle))
    assert(handle != nil, "handle casting")

    self.handle = handle!
    width = configuration.width
    height = configuration.height
    enableHardwareAcceleration = configuration.enableHardwareAcceleration
    self.registry = registry
    self.textureUpdateCallback = textureUpdateCallback

    super.init()

    worker.enqueue {
      self._init()
    }
  }

  deinit {
    worker.cancel()

    disposed = true
    disposeTextureId()
  }

  public func setSize(width: Int64?, height: Int64?) {
    worker.enqueue {
      self.width = width
      self.height = height
    }
  }

  private func _init() {
    let enableHardwareAcceleration =
      VideoOutput.isSimulator ? false : enableHardwareAcceleration

    NSLog(
      "VideoOutput: enableHardwareAcceleration: \(enableHardwareAcceleration)"
    )

    if VideoOutput.isSimulator {
      NSLog(
        "VideoOutput: warning: hardware rendering is disabled in the iOS simulator, due to an incompatibility with OpenGL ES"
      )
    }

    // Immuch360: TextureHW is nil when OpenGL gives no context (a Mac virtual machine, or a macOS without OpenGL):
    // the software rendering of TextureSW then, as with hardware acceleration off, instead of a crash
    var hardwareTexture: TextureHW? = nil
    if enableHardwareAcceleration {
      hardwareTexture = TextureHW(
        handle: handle,
        // Use `weak self` to prevent memory leaks
        updateCallback: { [weak self]() in
          guard let that = self else {
            return
          }
          that.updateCallback()
        }
      )
      if hardwareTexture == nil {
        NSLog(
          "VideoOutput: no OpenGL context for hardware rendering, software rendering instead"
        )
      }
    }

    if let hardwareTexture = hardwareTexture {
      hardware = hardwareTexture
      frameSource = "TextureHW"
      texture = SafeResizableTexture(hardwareTexture)
    } else {
      frameSource = "TextureSW"
      texture = SafeResizableTexture(
        TextureSW(
          handle: handle,
          // Use `weak self` to prevent memory leaks
          updateCallback: { [weak self]() in
            guard let that = self else {
              return
            }
            that.updateCallback()
          }
        )
      )
    }

    DispatchQueue.main.sync { [weak self]() in
      guard let that = self else {
        return
      }
      that.registerTextureId()
    }
  }

  // Must be run on the main thread
  private func registerTextureId() {
    // Textures must be registered on the platform thread.
    flutterTexture.setInner(texture)
    textureId = registry.register(flutterTexture)
    // textureUpdateCallback must run on the main thread
    textureUpdateCallback(textureId, CGSize(width: 0, height: 0))
  }

  private func disposeTextureId() {
    let registry_ = self.registry
    let textureId_ = self.textureId
    textureId = -1
    DispatchQueue.main.async {
      // Textures must be unregistered on the platform thread
      registry_.unregisterTexture(textureId_)
    }
  }

  public func updateCallback() {
    worker.enqueue {
      self._updateCallback()
    }
  }

  private func _updateCallback() {
    if #available(macOS 10.15, *), let spatial = spatialOutput {
      _updateSpatial(spatial)
      return
    }

    let size = videoSize

    if size.width == 0 || size.height == 0 {
      return
    }

    if currentSize != size {
      currentSize = size

      texture.resize(size)
    }
    if reportedSize != size {
      reportedSize = size
      DispatchQueue.main.sync { [weak self] in
        guard let that = self else { return }
        // textureUpdateCallback must run on the main thread
        that.textureUpdateCallback(that.textureId, size)
      }
    }

    if disposed {
      return
    }

    texture.render(size)
    DispatchQueue.main.sync { [weak self] in
      guard let that = self else { return }
      // Textures must be marked as available from the main thread
      that.registry.textureFrameAvailable(that.textureId)
    }
  }

  // MARK: - Immuch360, the Spatial passes (IMMUCH360-NOTE.md, patch 18)

  @available(macOS 10.15, *)
  private var spatialOutput: SpatialMetalOutput? {
    spatialLock.lock()
    defer { spatialLock.unlock() }
    return spatialObject as? SpatialMetalOutput
  }

  /// The video's own size, turned as mpv shows it, whatever size Dart fixed
  private var naturalVideoSize: CGSize {
    let params = MPVHelpers.getVideoOutParams(handle)
    let turned = params.rotate == 90 || params.rotate == 270
    return CGSize(
      width: Double(turned ? params.dh : params.dw),
      height: Double(turned ? params.dw : params.dh)
    )
  }

  /// Turns the passes on with the arguments of VideoOutputManager.SetSpatial, or changes their setup, or turns them
  /// off; [completion] gets the answer of ProjectionResult (on the worker)
  public func setSpatial(_ arguments: [String: Any], completion: @escaping ([String: Any]) -> Void) {
    worker.enqueue { [weak self] in
      guard let that = self else {
        completion(["ok": false, "reason": "no video output"])
        return
      }
      completion(that._setSpatial(arguments))
    }
  }

  private func _setSpatial(_ arguments: [String: Any]) -> [String: Any] {
    let enabled = (arguments["enabled"] as? NSNumber)?.boolValue ?? false
    let viewpoint = (arguments["viewpoint"] as? NSNumber).map { Float(truncating: $0) }
    guard #available(macOS 10.15, *) else {
      return ["ok": false, "reason": "macOS 10.15 or later is needed for Metal"]
    }
    if !enabled {
      // The Spatial passes off; renderer C's 360 view, which SetProjection turns off, is left as it is
      if let spatial = spatialOutput, !spatial.setup.projection {
        _disableMetal()
      }
      return ["ok": true]
    }
    return _enableMetal(SpatialMetalOutput.Setup.from(arguments), viewpoint: viewpoint)
  }

  /// Renderer C's 360 view on macOS (IMMUCH360-NOTE.md, patches 20 and 22): the arguments of
  /// VideoOutputManager.SetProjection; kind 0 (an equirectangular frame) is drawn by the viewport pass of the Metal
  /// output, kinds 1 and 2 (the stitches of the raw 360 cameras) by the Metal port of renderer C's stitches, the other
  /// kinds are answered not ok with their reason (and a projection that was on goes off, as on Windows: the player
  /// draws flat). The answer is ProjectionResult's, with the device's name in glRenderer.
  public func setProjection(_ arguments: [String: Any], completion: @escaping ([String: Any]) -> Void) {
    worker.enqueue { [weak self] in
      guard let that = self else {
        completion(["ok": false, "reason": "no video output"])
        return
      }
      completion(that._setProjection(arguments))
    }
  }

  private func _setProjection(_ arguments: [String: Any]) -> [String: Any] {
    let enabled = (arguments["enabled"] as? NSNumber)?.boolValue ?? false
    guard #available(macOS 10.15, *) else {
      return ["ok": false, "reason": "macOS 10.15 or later is needed for Metal"]
    }
    let projectionOn = spatialOutput?.setup.projection ?? false
    if !enabled {
      if projectionOn {
        _disableMetal()
      }
      return ["ok": true]
    }
    let (setup, reason) = SpatialMetalOutput.Setup.projection(from: arguments)
    guard let setup else {
      if projectionOn {
        _disableMetal()
      }
      return ["ok": false, "reason": reason ?? "not on this system yet"]
    }
    return _enableMetal(setup, viewpoint: nil)
  }

  /// The Metal output on with [setup]: the one on changes its setup when it draws the same thing (Spatial passes, or
  /// renderer C's view), else a new one replaces it
  @available(macOS 10.15, *)
  private func _enableMetal(_ setup: SpatialMetalOutput.Setup, viewpoint: Float?) -> [String: Any] {
    var reason = ""
    if let existing = spatialOutput, existing.setup.projection == setup.projection {
      existing.apply(setup)
      // Patch 22: the pipeline of a stitch is made the first time one is set up; one that cannot be made leaves the
      // player flat, with the reason
      if let problem = existing.prepare() {
        _disableMetal()
        return ["ok": false, "reason": problem]
      }
      if let viewpoint {
        existing.setViewpoint(viewpoint)
      }
    } else {
      let (made, why) = SpatialMetalOutput.make(setup: setup, viewpoint: viewpoint)
      guard let made else {
        return ["ok": false, "reason": why]
      }
      reason = why
      made.frameSource = frameSource
      made.stabilization = stabilization
      setSpatialObject(made)
      hardware?.finishBeforeRead = true
      // The frame at the size the passes ask for
      currentSize = .zero
    }
    let spatial = spatialOutput!
    let frame = spatial.frameSize(video: naturalVideoSize)
    let output = spatial.outputSize(frame: frame)
    // The frame shown at once, a paused one included
    _updateSpatial(spatial)
    var answer: [String: Any] = [
      "ok": true,
      "glRenderer": "Metal (\(spatial.renderer.deviceName))",
      "outputWidth": Int(output.width),
      "outputHeight": Int(output.height),
      "frameSource": frameSource,
    ]
    if !reason.isEmpty {
      answer["reason"] = reason
    }
    return answer
  }

  /// The Metal output off: the frame of mpv at the video's size again, and Flutter told its size
  private func _disableMetal() {
    setSpatialObject(nil)
    hardware?.finishBeforeRead = false
    flutterTexture.setSpatial(nil)
    currentSize = .zero
    reportedSize = .zero
    _updateCallback()
  }

  private func setSpatialObject(_ object: AnyObject?) {
    spatialLock.lock()
    spatialObject = object
    spatialLock.unlock()
  }

  /// The viewpoint, from 0 (the left camera) to 1 (the right one); the frame kept is drawn again. False when the
  /// passes are off.
  public func setViewpoint(_ viewpoint: Float) -> Bool {
    guard #available(macOS 10.15, *), let spatial = spatialOutput else { return false }
    spatial.setViewpoint(viewpoint)
    queueRedraw()
    return true
  }

  /// The view of an equirectangular video, as ProjectionOutput.setView gives it; [sharp] while it rests
  public func setView(yaw: Float, pitch: Float, fov: Float, sharp: Bool = true) -> Bool {
    guard #available(macOS 10.15, *), let spatial = spatialOutput else { return false }
    spatial.setView(yaw: yaw, pitch: pitch, fov: fov, sharp: sharp)
    queueRedraw()
    return true
  }

  /// The map of ProjectionStats while renderer C's 360 view is on (renderer C's shape, with the frames copied and the
  /// way mpv hands them over), else that it is off
  public func projectionStats(probe: Bool) -> [String: Any]? {
    guard #available(macOS 10.15, *), let spatial = spatialOutput, spatial.setup.projection else {
      return ["enabled": false]
    }
    if probe {
      // The pixels come with the next draw
      defer { queueRedraw() }
      return spatial.stats(probe: true)
    }
    return spatial.stats(probe: false)
  }

  /// Immuch360 (IMMUCH360-NOTE.md, patch 23): VideoOutputManager.SetStabilization, renderer C's call of patch 14: the
  /// switch, and the table of corrections of a raw 360 video when "table" is true (none removes it). The stitch of the
  /// frame shown is drawn again at once, a paused one included. The answer is StabilizationResult's: not ok with the
  /// reason of a table that cannot be used, as renderer C checks it.
  public func setStabilization(_ arguments: [String: Any]) -> [String: Any] {
    guard #available(macOS 10.15, *) else {
      return ["ok": false, "reason": "macOS 10.15 or later is needed for Metal"]
    }
    let (change, reason) = StabilizationChange.of(arguments)
    guard let change else {
      return ["ok": false, "reason": reason ?? "no table"]
    }
    stabilization.apply(change)
    if spatialOutput != nil {
      queueRedraw()
    }
    return ["ok": true]
  }

  /// What the stabilisation reads of mpv (patch 23): time-pos, container-fps, speed, the target time of the frame mpv
  /// draws next and mpv's clock
  private var stabilizationReads: StabilizationReads {
    let handle = self.handle
    func double(_ name: String) -> Double? {
      var value = 0.0
      return mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
    }
    return StabilizationReads(
      timePos: { double("time-pos") },
      containerFps: { double("container-fps") },
      targetTime: { [weak self] in self?.texture?.nextFrameTargetTime() ?? 0 },
      now: { mpv_get_time_us(handle) },
      speed: { double("speed") }
    )
  }

  public func setSpatialDebug(_ disparityMap: Bool) -> Bool {
    guard #available(macOS 10.15, *), let spatial = spatialOutput else { return false }
    spatial.setDebug(disparityMap)
    queueRedraw()
    return true
  }

  /// The map of SpatialStats; with the passes off, only that they are off, as on Windows
  public func spatialStats(probe: Bool) -> [String: Any]? {
    guard #available(macOS 10.15, *), let spatial = spatialOutput, !spatial.setup.projection else {
      return ["enabled": false, "spatial": false]
    }
    if probe {
      // The pixels come with the next draw
      defer { queueRedraw() }
      return spatial.stats(probe: true)
    }
    return spatial.stats(probe: false)
  }

  /// One redraw of the frame kept at a time: a viewpoint that moves faster than the passes draw is merged
  private func queueRedraw() {
    spatialLock.lock()
    let queued = redrawQueued
    redrawQueued = true
    spatialLock.unlock()
    if queued {
      return
    }
    worker.enqueue { [weak self] in
      guard let that = self else { return }
      that.spatialLock.lock()
      that.redrawQueued = false
      that.spatialLock.unlock()
      guard #available(macOS 10.15, *), let spatial = that.spatialOutput, !that.disposed else { return }
      guard that.currentSize.width > 0, that.currentSize.height > 0,
        let kept = that.texture.copyPixelBuffer()?.takeRetainedValue()
      else {
        return
      }
      let output = spatial.outputSize(frame: that.currentSize)
      // Patch 23: a frame drawn before the stabilisation went on takes time-pos as its time
      that.stabilization.frameKept(that.stabilizationReads)
      that.present(spatial, source: kept, output: output, newFrame: false)
    }
  }

  /// A new frame of mpv through the passes: mpv draws at the frame size, the passes into the output
  @available(macOS 10.15, *)
  private func _updateSpatial(_ spatial: SpatialMetalOutput) {
    let frame = spatial.frameSize(video: naturalVideoSize)
    if frame.width == 0 || frame.height == 0 {
      return
    }
    if currentSize != frame {
      currentSize = frame
      texture.resize(frame)
    }
    if disposed {
      return
    }
    // Patch 23: the time of the frame mpv is about to hand over, read before it is drawn (stabilization.h)
    stabilization.newFrame(stabilizationReads)
    texture.render(frame)
    guard let source = texture.copyPixelBuffer()?.takeRetainedValue() else {
      return
    }
    present(spatial, source: source, output: spatial.outputSize(frame: frame), newFrame: true)
  }

  @available(macOS 10.15, *)
  private func present(_ spatial: SpatialMetalOutput, source: CVPixelBuffer, output: CGSize, newFrame: Bool) {
    if reportedSize != output {
      reportedSize = output
      DispatchQueue.main.sync { [weak self] in
        guard let that = self else { return }
        that.textureUpdateCallback(that.textureId, output)
      }
    }
    guard spatial.draw(source: source, size: output, newFrame: newFrame), let drawn = spatial.current else {
      return
    }
    flutterTexture.setSpatial(drawn)
    DispatchQueue.main.sync { [weak self] in
      guard let that = self else { return }
      that.registry.textureFrameAvailable(that.textureId)
    }
  }

    private var videoSize: CGSize {
        // fixed size
        if width != nil && height != nil {
            return CGSize(
                width: Double(width!),
                height: Double(height!)
            )
        }
        
        let params = MPVHelpers.getVideoOutParams(handle)
        return CGSize(
            width: Double(width ?? (params.rotate == 0 || params.rotate == 180
                                    ? params.dw
                                    : params.dh)),
            height: Double(height ?? (params.rotate == 0 || params.rotate == 180
                                      ? params.dh
                                      : params.dw))
        )
  }
}

/// Immuch360 (IMMUCH360-NOTE.md, patch 18): the texture registered with Flutter. It shows the output of the Spatial
/// passes while they run, else the frame of mpv's texture, so that turning the passes on or off keeps the texture id
/// the VideoController holds.
final class SpatialSwitchTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var inner: FlutterTexture?
  private var spatial: CVPixelBuffer?

  func setInner(_ texture: FlutterTexture) {
    lock.lock()
    inner = texture
    lock.unlock()
  }

  func setSpatial(_ buffer: CVPixelBuffer?) {
    lock.lock()
    spatial = buffer
    lock.unlock()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    let buffer = spatial
    let texture = inner
    lock.unlock()
    if let buffer {
      return Unmanaged.passRetained(buffer)
    }
    return texture?.copyPixelBuffer()
  }
}
