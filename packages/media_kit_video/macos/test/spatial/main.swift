// Immuch360 (IMMUCH360-NOTE.md, patches 18 and 20): the Spatial passes of macOS (plugin/spatial) and renderer C's 360
// view on the Mac's Metal device, without Flutter or mpv. Built by swiftc with the three files of plugin/spatial and
// the two that make mpv's pixel buffers:
//
//   cd packages/media_kit_video/macos
//   xcrun swiftc -O -target "$(uname -m)-apple-macos12.0" -o /tmp/spatial_metal_test -Xcc -DGL_SILENCE_DEPRECATION \
//     media_kit_video/Sources/media_kit_video/plugin/spatial/*.swift \
//     media_kit_video/Sources/media_kit_video/plugin/common/TextureSWContext.swift \
//     media_kit_video/Sources/media_kit_video/plugin/gl/OpenGLHelpers.swift test/spatial/main.swift \
//     && /tmp/spatial_metal_test
//
// What it checks, on a random dot stereo pair whose square stands 8 pixels nearer than its background (the right eye
// shows it 8 pixels further left), side by side in an IOSurface pixel buffer as mpv's TextureHW and TextureSW make
// them:
// - the shaders compile and every pass is made;
// - the view at p = 0 is the left eye, at p = 1 the right eye, and half way the square moved by 4 pixels while the
//   background stayed; the same from a frame that is no IOSurface (the copy path);
// - the top bottom layout and the swapped one give the same view;
// - the output takes the shape of one eye inside the box, and the five pixels and the middle row of the probe;
// - an equirectangular VR180 pair: ahead the picture, behind black;
// - the time of a draw at the HIGH tier on this device.
// Immuch360, patch 20, renderer C's 360 view drawn by the viewport pass alone (SetProjection, kind 0), on frames whose
// colour is their own direction (red the longitude, green the latitude, blue 128), checked against the direction a
// sphere seen from its centre shows at the probe's five pixels (renderer C's places, rows from the top):
// - the setup of SetProjection's arguments: kind 0 drawn, the stitches refused with a reason, the frame cap of a tier;
// - only the viewport and the passthrough made for a projection, no Spatial pass;
// - a 360 frame: five views, the full sphere wrapping behind the viewer, nothing black;
// - a VR180 side by side frame: the left eye's half sphere ahead, black behind, nothing of the right eye;
// - a top and bottom 3D 360 frame: the top eye on the whole sphere, nothing of the bottom eye, the poles included;
// - the sharper filter while the view rests (Catmull-Rom, a steeper edge than bilinear) and, on a 8192 x 4096 frame
//   shrunk into a 640 x 360 view, the four reads (less shimmer than one bilinear read), with renderer C's texels per
//   pixel in the stats;
// - the frames of mpv's two pixel buffers (TextureSW's and TextureHW's) read without a copy, a plain buffer copied and
//   counted; the stats in renderer C's shape.
// Immuch360, patch 22, renderer C's stitches of the raw 360 cameras (kinds 1 and 2) ported to Metal:
// - SetProjection's typed lists read by their element type, the nested map of the uniforms included;
// - every fixture of common/renderer/test/stitch_fixtures.txt (what the plugin's Dart makes of the rawProjection the
//   app sends for an X3 side by side file, a DJI Osmo 360 file stacked and one lens alone, an Insta360 split pair,
//   a GoPro MAX file stacked and one track alone) drawn at eight views, written as PPM to $STITCH_OUT and, with
//   $STITCH_REFERENCE (the pictures of linux/test/stitch_reference.cc on Mesa's llvmpipe), compared with renderer C's
//   picture of the same frame and view: a mean difference of at most 1.5 of 255, at most 0.5 % of the pixels apart;
// - two tracks read through uTracks give the picture of the same lenses as regions of one frame; one lens or one EAC
//   track decoded leaves the rest black; the stats and texels per pixel of a stitch;
// - the widest texture side of the device, two 5.7K streams stacked (11,520 wide) stitched, a wider frame capped.
// Immuch360, patch 23, the stabilisation of the stitches (SetStabilization): two fixtures turned by a correction
// compared with renderer C's pictures like the others; a turn of 90 degrees shows the plain view 90 degrees aside; the
// correction follows the frame's time and the switch; the stats count the stabilised views, none for an
// equirectangular video.
// Built with plugin/common/TextureSWContext.swift and plugin/gl/OpenGLHelpers.swift too (see the CI step).
// Exits with 1 when a check failed.

import CoreVideo
import Foundation
import Metal

var failures = 0

func check(_ condition: Bool, _ message: String) {
  if condition {
    print("ok: \(message)")
  } else {
    print("FAILED: \(message)")
    failures += 1
  }
}

let eyeWidth = 256
let eyeHeight = 128
let disparity = 8
let squareLeft = 96
let squareRight = 160
let squareTop = 32
let squareBottom = 96

/// Grey dots of 2 x 2 pixels, the same pattern for both eyes, the square shifted in the right eye
func eyes() -> (left: [UInt8], right: [UInt8]) {
  // A fixed sequence (a linear congruential generator), so that every run draws the same pair
  var state: UInt32 = 12345
  func next() -> UInt8 {
    state = state &* 1_103_515_245 &+ 12345
    return UInt8((state >> 16) & 0xff)
  }
  let dotsWidth = eyeWidth / 2 + disparity
  var background = [UInt8](repeating: 0, count: dotsWidth * (eyeHeight / 2))
  var square = [UInt8](repeating: 0, count: dotsWidth * (eyeHeight / 2))
  for i in 0..<background.count {
    background[i] = next() > 127 ? 230 : 25
    square[i] = next() > 127 ? 210 : 45
  }
  func dot(_ table: [UInt8], _ x: Int, _ y: Int) -> UInt8 {
    table[(y / 2) * dotsWidth + min(max(x, 0), 2 * dotsWidth - 1) / 2]
  }
  var left = [UInt8](repeating: 0, count: eyeWidth * eyeHeight)
  var right = [UInt8](repeating: 0, count: eyeWidth * eyeHeight)
  for y in 0..<eyeHeight {
    for x in 0..<eyeWidth {
      let inSquareRows = y >= squareTop && y < squareBottom
      // Left eye: the square at [96, 160)
      if inSquareRows && x >= squareLeft && x < squareRight {
        left[y * eyeWidth + x] = dot(square, x - squareLeft, y)
      } else {
        left[y * eyeWidth + x] = dot(background, x, y)
      }
      // Right eye: the square 8 pixels to the left, the background as it is
      let shifted = x + disparity
      if inSquareRows && shifted >= squareLeft && shifted < squareRight {
        right[y * eyeWidth + x] = dot(square, shifted - squareLeft, y)
      } else {
        right[y * eyeWidth + x] = dot(background, x, y)
      }
    }
  }
  return (left, right)
}

enum Arrangement { case sideBySide, topBottom, sideBySideSwapped }

func frame(_ pair: (left: [UInt8], right: [UInt8]), _ arrangement: Arrangement, ioSurface: Bool) -> CVPixelBuffer {
  let width = arrangement == .topBottom ? eyeWidth : 2 * eyeWidth
  let height = arrangement == .topBottom ? 2 * eyeHeight : eyeHeight
  // Without the IOSurface and Metal keys the buffer is plain memory, which the passes copy
  var attributes: [CFString: Any] = [:]
  if ioSurface {
    attributes[kCVPixelBufferMetalCompatibilityKey] = true
    attributes[kCVPixelBufferIOSurfacePropertiesKey] = [String: Any]()
  }
  var made: CVPixelBuffer?
  let status = CVPixelBufferCreate(
    kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
  precondition(status == kCVReturnSuccess, "CVPixelBufferCreate \(status)")
  let buffer = made!
  CVPixelBufferLockBaseAddress(buffer, [])
  let stride = CVPixelBufferGetBytesPerRow(buffer)
  let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
  for y in 0..<eyeHeight {
    for x in 0..<eyeWidth {
      let l = pair.left[y * eyeWidth + x]
      let r = pair.right[y * eyeWidth + x]
      let (first, second) = arrangement == .sideBySideSwapped ? (r, l) : (l, r)
      let a: (Int, Int)
      let b: (Int, Int)
      switch arrangement {
      case .topBottom:
        a = (x, y)
        b = (x, y + eyeHeight)
      default:
        a = (x, y)
        b = (x + eyeWidth, y)
      }
      for (point, value) in [(a, first), (b, second)] {
        let at = bytes + point.1 * stride + point.0 * 4
        at[0] = value
        at[1] = value
        at[2] = value
        at[3] = 255
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(buffer, [])
  return buffer
}

/// The green channel of a BGRA pixel buffer, row by row
func gray(_ buffer: CVPixelBuffer) -> (width: Int, height: Int, pixels: [UInt8]) {
  CVPixelBufferLockBaseAddress(buffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
  let width = CVPixelBufferGetWidth(buffer)
  let height = CVPixelBufferGetHeight(buffer)
  let stride = CVPixelBufferGetBytesPerRow(buffer)
  let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
  var pixels = [UInt8](repeating: 0, count: width * height)
  for y in 0..<height {
    for x in 0..<width {
      pixels[y * width + x] = bytes[y * stride + x * 4 + 1]
    }
  }
  return (width, height, pixels)
}

/// The mean absolute difference of [view] and [eye] (both eyeWidth x eyeHeight) over the inner part, away from the
/// borders the passes call unreliable
func difference(_ view: [UInt8], _ eye: [UInt8], rows: Range<Int> = 8..<(eyeHeight - 8)) -> Double {
  var sum = 0
  var count = 0
  for y in rows {
    for x in 24..<(eyeWidth - 24) {
      sum += abs(Int(view[y * eyeWidth + x]) - Int(eye[y * eyeWidth + x]))
      count += 1
    }
  }
  return Double(sum) / Double(max(count, 1))
}

/// The shift s, from -12 to 12, that best matches view(x) = eye(x + s) over the columns and rows given
func bestShift(_ view: [UInt8], _ eye: [UInt8], columns: Range<Int>, rows: Range<Int>) -> Int {
  var best = 0
  var bestCost = Int.max
  for shift in -12...12 {
    var cost = 0
    for y in rows {
      for x in columns {
        let source = min(max(x + shift, 0), eyeWidth - 1)
        cost += abs(Int(view[y * eyeWidth + x]) - Int(eye[y * eyeWidth + source]))
      }
    }
    if cost < bestCost {
      bestCost = cost
      best = shift
    }
  }
  return best
}

guard #available(macOS 10.15, *) else {
  print("FAILED: macOS 10.15 or later is needed")
  exit(1)
}

guard let device = MTLCreateSystemDefaultDevice() else {
  print("FAILED: no Metal device on this Mac")
  exit(1)
}
print("Metal device: \(device.name)")

let pair = eyes()

func makeOutput(_ layout: SpatialMetalLayout, quality: SpatialMetalQuality = .high) -> SpatialMetalOutput {
  var setup = SpatialMetalOutput.Setup()
  setup.layout = layout
  setup.quality = quality
  setup.adaptive = false
  setup.outputWidth = eyeWidth
  setup.outputHeight = eyeHeight
  let (made, reason) = SpatialMetalOutput.make(setup: setup, viewpoint: 0.5)
  guard let output = made else {
    print("FAILED: the passes cannot be made: \(reason)")
    exit(1)
  }
  return output
}

/// The view at [viewpoint] of [source] after a few frames of the same pair, then a settled redraw
func view(_ output: SpatialMetalOutput, _ source: CVPixelBuffer, _ viewpoint: Float) -> [UInt8] {
  let size = output.outputSize(frame: CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)))
  output.setViewpoint(viewpoint)
  for _ in 0..<4 {
    _ = output.draw(source: source, size: size, newFrame: true)
  }
  let drawn = output.draw(source: source, size: size, newFrame: false)
  check(drawn, "a draw at p = \(viewpoint)")
  let pixels = gray(output.current!)
  precondition(pixels.width == eyeWidth && pixels.height == eyeHeight, "output \(pixels.width) x \(pixels.height)")
  return pixels.pixels
}

// 1. The passes, and the views of a side by side pair
let sideBySide = makeOutput(.sideBySide)
check(sideBySide.renderer.stereoAvailable, "every pass is made (\(sideBySide.renderer.error))")
let source = frame(pair, .sideBySide, ioSurface: true)
let outputSize = sideBySide.outputSize(frame: CGSize(width: 2 * eyeWidth, height: eyeHeight))
check(
  outputSize == CGSize(width: eyeWidth, height: eyeHeight),
  "the output takes the shape of one eye in the box: \(outputSize)")

let atLeft = view(sideBySide, source, 0)
let atRight = view(sideBySide, source, 1)
let halfWay = view(sideBySide, source, 0.5)
let leftDifference = difference(atLeft, pair.left)
let rightDifference = difference(atRight, pair.right)
check(leftDifference < 3, "p = 0 is the left eye (mean difference \(leftDifference))")
check(rightDifference < 3, "p = 1 is the right eye (mean difference \(rightDifference))")
let squareRows = (squareTop + 6)..<(squareBottom - 6)
let squareShift = bestShift(halfWay, pair.left, columns: (squareLeft + 4)..<(squareRight - 12), rows: squareRows)
check(abs(squareShift - disparity / 2) <= 1, "half way the square moved by half its disparity: \(squareShift) px")
let backgroundShift = bestShift(halfWay, pair.left, columns: 24..<80, rows: squareRows)
check(abs(backgroundShift) <= 1, "and the background stayed: \(backgroundShift) px")

// 2. The copy path: a frame that is no IOSurface gives the same view
let copied = makeOutput(.sideBySide)
let copiedView = view(copied, frame(pair, .sideBySide, ioSurface: false), 0.5)
let copyDifference = difference(copiedView, halfWay)
check(copyDifference < 1, "a frame that is no IOSurface gives the same view (difference \(copyDifference))")

// 3. Top bottom and swapped layouts
let topBottomView = view(makeOutput(.topBottom), frame(pair, .topBottom, ioSurface: true), 0.5)
let topBottomDifference = difference(topBottomView, halfWay)
check(topBottomDifference < 4, "top bottom gives the side by side view (difference \(topBottomDifference))")
let swappedView = view(makeOutput(.sideBySideSwapped), frame(pair, .sideBySideSwapped, ioSurface: true), 0.5)
let swappedDifference = difference(swappedView, halfWay)
check(swappedDifference < 1, "swapped eyes give the same view (difference \(swappedDifference))")

// 4. The probe and the figures
_ = sideBySide.stats(probe: true)
let probeSize = sideBySide.outputSize(frame: CGSize(width: 2 * eyeWidth, height: eyeHeight))
_ = sideBySide.draw(source: source, size: probeSize, newFrame: false)
let stats = sideBySide.stats(probe: false)
let probe = stats["probe"] as? [Int] ?? []
let probeRow = stats["probeRow"] as? [Int] ?? []
check(probe.count == 5, "five pixels in the probe")
check(probeRow.count == eyeWidth, "the middle row in the probe (\(probeRow.count) pixels)")
check(probe.allSatisfy { ($0 >> 24) & 0xff == 255 }, "opaque pixels in the probe")
check((stats["stereo"] as? Bool) == true, "the stats say stereo")
check((stats["disparityWidth"] as? Int) == SpatialMetalQuality.high.mapWidth, "the HIGH map")
check(((stats["redraws"] as? Int) ?? 0) >= 1, "redraws counted")

// 5. An equirectangular VR180 pair of a flat grey: ahead the picture, behind black
var equirectSetup = SpatialMetalOutput.Setup()
equirectSetup.layout = .sideBySide
equirectSetup.equirect = true
equirectSetup.halfSphere = true
equirectSetup.outputWidth = 160
equirectSetup.outputHeight = 90
let (equirectMade, equirectReason) = SpatialMetalOutput.make(setup: equirectSetup, viewpoint: 0.5)
if let equirect = equirectMade {
  let greyPair = (
    left: [UInt8](repeating: 200, count: eyeWidth * eyeHeight),
    right: [UInt8](repeating: 200, count: eyeWidth * eyeHeight)
  )
  let greySource = frame(greyPair, .sideBySide, ioSurface: true)
  let size = equirect.outputSize(frame: CGSize(width: 2 * eyeWidth, height: eyeHeight))
  check(size == CGSize(width: 160, height: 90), "an equirectangular output fills the box: \(size)")
  func centre(yaw: Float) -> UInt8 {
    equirect.setView(yaw: yaw, pitch: 0, fov: 60)
    _ = equirect.draw(source: greySource, size: size, newFrame: true)
    let pixels = gray(equirect.current!)
    return pixels.pixels[(pixels.height / 2) * pixels.width + pixels.width / 2]
  }
  let ahead = centre(yaw: 0)
  let behind = centre(yaw: 180)
  check(abs(Int(ahead) - 200) <= 3, "ahead of a VR180 eye: the picture (\(ahead))")
  check(behind <= 3, "behind a VR180 eye: black (\(behind))")
} else {
  check(false, "the equirectangular passes: \(equirectReason)")
}

// 6. The time of a draw of a 1920 x 1080 pair at the HIGH tier
var bigSetup = SpatialMetalOutput.Setup()
bigSetup.quality = .high
bigSetup.adaptive = false
bigSetup.outputWidth = 1920
bigSetup.outputHeight = 1080
if let big = SpatialMetalOutput.make(setup: bigSetup, viewpoint: 0.3).0,
  let bigSource = SpatialMetalOutput.makePixelBuffer(width: 3840, height: 1080)
{
  let size = big.outputSize(frame: CGSize(width: 3840, height: 1080))
  for _ in 0..<5 {
    _ = big.draw(source: bigSource, size: size, newFrame: true)
  }
  var times: [Double] = []
  for _ in 0..<20 {
    let start = CFAbsoluteTimeGetCurrent()
    _ = big.draw(source: bigSource, size: size, newFrame: true)
    times.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
  }
  times.sort()
  print(
    String(
      format: "a 3840 x 1080 pair to a %d x %d view at HIGH: median %.2f ms, slowest %.2f ms on %@", Int(size.width),
      Int(size.height), times[times.count / 2], times.last!, device.name))
  check(times[times.count / 2] < 1000, "a large draw completes")
} else {
  check(false, "the passes for a 1920 x 1080 view")
}

// MARK: - Immuch360, patch 20: renderer C's 360 view

/// A BGRA pixel buffer of [width] x [height] filled by [colour] (r, g, b of each pixel, top left origin); an IOSurface
/// as mpv's are, or plain memory
func makeFrame(
  width: Int, height: Int, ioSurface: Bool = true, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)
) -> CVPixelBuffer {
  var attributes: [CFString: Any] = [:]
  if ioSurface {
    attributes[kCVPixelBufferMetalCompatibilityKey] = true
    attributes[kCVPixelBufferIOSurfacePropertiesKey] = [String: Any]()
  }
  var made: CVPixelBuffer?
  let status = CVPixelBufferCreate(
    kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
  precondition(status == kCVReturnSuccess, "CVPixelBufferCreate \(status)")
  fill(made!, colour)
  return made!
}

func fill(_ buffer: CVPixelBuffer, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) {
  CVPixelBufferLockBaseAddress(buffer, [])
  defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
  let width = CVPixelBufferGetWidth(buffer)
  let height = CVPixelBufferGetHeight(buffer)
  let stride = CVPixelBufferGetBytesPerRow(buffer)
  let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
  for y in 0..<height {
    let row = bytes + y * stride
    for x in 0..<width {
      let (r, g, b) = colour(x, y)
      row[x * 4] = b
      row[x * 4 + 1] = g
      row[x * 4 + 2] = r
      row[x * 4 + 3] = 255
    }
  }
}

/// The rows of [buffer] holding a pixel [off] says is wrong, and the first such pixel, for the messages
func offRows(_ buffer: CVPixelBuffer, _ off: ((Int, Int, Int)) -> Bool) -> String {
  let all = pixels(buffer)
  var rows: [Int] = []
  var first = ""
  for y in 0..<all.height {
    for x in 0..<all.width where off(all.rgb[y * all.width + x]) {
      if first.isEmpty { first = "first at (\(x), \(y)): \(all.rgb[y * all.width + x])" }
      rows.append(y)
      break
    }
  }
  return rows.isEmpty ? "" : "rows \(rows.prefix(8))\(rows.count > 8 ? "..." : "") of \(all.height), \(first)"
}

/// Every pixel of a BGRA buffer as (r, g, b), row by row
func pixels(_ buffer: CVPixelBuffer) -> (width: Int, height: Int, rgb: [(Int, Int, Int)]) {
  CVPixelBufferLockBaseAddress(buffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
  let width = CVPixelBufferGetWidth(buffer)
  let height = CVPixelBufferGetHeight(buffer)
  let stride = CVPixelBufferGetBytesPerRow(buffer)
  let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
  var rgb: [(Int, Int, Int)] = []
  rgb.reserveCapacity(width * height)
  for y in 0..<height {
    for x in 0..<width {
      let at = bytes + y * stride + x * 4
      rgb.append((Int(at[2]), Int(at[1]), Int(at[0])))
    }
  }
  return (width, height, rgb)
}

func coded(_ value: Double) -> UInt8 { UInt8(max(0, min(255, (value * 255).rounded()))) }

/// The colour of a direction: red the longitude (-180 to 180 degrees), green the latitude (-90 to 90), blue 128
func directionColour(longitude: Double, latitude: Double) -> (UInt8, UInt8, UInt8) {
  (coded(longitude / 360 + 0.5), coded(latitude / 180 + 0.5), 128)
}

/// An equirectangular frame of the whole sphere coded by direction
func sphereColour(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> (UInt8, UInt8, UInt8) {
  directionColour(
    longitude: (Double(x) + 0.5) / Double(width) * 360 - 180, latitude: 90 - (Double(y) + 0.5) / Double(height) * 180)
}

/// The direction a pixel of a view shows, longitude and latitude in degrees: renderer C's formula (projection_view.h,
/// projection_shaders.h), the first row the top of the view
func viewDirection(yaw: Double, pitch: Double, fov: Double, width: Int, height: Int, x: Int, y: Int) -> (Double, Double) {
  let half = tan(fov * Double.pi / 360)
  let aspect = Double(width) / Double(height)
  let tx = (Double(x) + 0.5) / Double(width)
  let ty = (Double(y) + 0.5) / Double(height)
  let rx = -half * aspect + 2 * half * aspect * tx
  let ry = half - 2 * half * ty
  let cy = cos(yaw * Double.pi / 180)
  let sy = sin(yaw * Double.pi / 180)
  let cp = cos(pitch * Double.pi / 180)
  let sp = sin(pitch * Double.pi / 180)
  let dx = cy * rx - sy * sp * ry + sy * cp
  let dy = cp * ry + sp
  let dz = -sy * rx - cy * sp * ry + cy * cp
  let n = (dx * dx + dy * dy + dz * dz).squareRoot()
  return (atan2(dx, dz) * 180 / Double.pi, asin(dy / n) * 180 / Double.pi)
}

func wrapDegrees(_ degrees: Double) -> Double {
  var value = (degrees + 180).truncatingRemainder(dividingBy: 360)
  if value < 0 { value += 360 }
  return value - 180
}

/// The probe's five places, renderer C's (ProjectionRenderer::ReadProbe): rows from the top of the view
func probePoints(_ width: Int, _ height: Int) -> [(Int, Int)] {
  [
    (width / 2, height / 2), (width / 2, height / 8), (width / 2, height - height / 8 - 1), (width / 8, height / 2),
    (width - width / 8 - 1, height / 2),
  ]
}

/// SetProjection's arguments as the plugin hands them over (ProjectionSetup.toArguments, Float64List unpacked)
func projectionArguments(
  kind: Int = 0, eye: [Double] = [0, 0, 1, 1], crop: [Double] = [0, 0, 1, 1], maxFrameWidth: Int = 2880,
  maxFramePixels: Int = 2880 * 1440, width: Int = 320, height: Int = 180
) -> [String: Any] {
  [
    "enabled": NSNumber(value: true), "kind": NSNumber(value: kind), "eye": eye, "crop": crop,
    "tracks": NSNumber(value: 1), "streamsEnabled": [1.0, 1.0], "maxFrameWidth": NSNumber(value: maxFrameWidth),
    "maxFramePixels": NSNumber(value: maxFramePixels), "outputWidth": NSNumber(value: width),
    "outputHeight": NSNumber(value: height), "maxOutputHeight": NSNumber(value: 1440),
    "partnerStream": NSNumber(value: false), "secondary": NSNumber(value: false), "aspect": NSNumber(value: 0.0),
  ]
}

func projectionOutput(_ arguments: [String: Any]) -> SpatialMetalOutput? {
  let (setup, reason) = SpatialMetalOutput.Setup.projection(from: arguments)
  guard let setup else {
    check(false, "a projection setup: \(reason ?? "no reason")")
    return nil
  }
  let (made, why) = SpatialMetalOutput.make(setup: setup, viewpoint: nil)
  if made == nil {
    check(false, "a projection output: \(why)")
  }
  made?.frameSource = "test"
  return made
}

/// The view of [source] at a view: the probe's five pixels and the middle row, the output's size, the stats, and the
/// output's buffer
func drawView(
  _ output: SpatialMetalOutput, _ source: CVPixelBuffer, yaw: Float, pitch: Float, fov: Float, sharp: Bool = true
) -> (probe: [Int], row: [Int], width: Int, height: Int, stats: [String: Any], buffer: CVPixelBuffer?) {
  output.setView(yaw: yaw, pitch: pitch, fov: fov, sharp: sharp)
  let size = output.outputSize(
    frame: CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)))
  _ = output.stats(probe: true)
  let drawn = output.draw(source: source, size: size, newFrame: true)
  let stats = output.stats(probe: false)
  return (
    stats["probe"] as? [Int] ?? [], stats["probeRow"] as? [Int] ?? [], Int(size.width), Int(size.height), stats,
    drawn ? output.current : nil
  )
}

enum Expect { case coded, black, either }

/// Checks the probe of a view against the sphere: [expect] gives, for a direction, whether the frame's colour or black
/// must show there. Points near the seam behind (where the frame's red jumps) and near the poles are left out of the
/// colour check.
func checkProbe(
  _ name: String, _ drawn: (probe: [Int], row: [Int], width: Int, height: Int, stats: [String: Any], buffer: CVPixelBuffer?),
  yaw: Double, pitch: Double, fov: Double, tolerance: Double = 2.5, expect: (Double, Double) -> Expect = { _, _ in .coded }
) {
  guard drawn.probe.count == 5 else {
    check(false, "\(name): five probe pixels (\(drawn.probe.count))")
    return
  }
  var worst = 0.0
  var problems: [String] = []
  for (index, point) in probePoints(drawn.width, drawn.height).enumerated() {
    let pixel = drawn.probe[index]
    let r = Double(pixel & 0xff)
    let g = Double((pixel >> 8) & 0xff)
    let b = (pixel >> 16) & 0xff
    let (wantLon, wantLat) = viewDirection(
      yaw: yaw, pitch: pitch, fov: fov, width: drawn.width, height: drawn.height, x: point.0, y: point.1)
    switch expect(wantLon, wantLat) {
    case .black:
      if r > 3 || g > 3 || b > 3 {
        problems.append("point \(index) not black: \(Int(r)), \(Int(g)), \(b)")
      }
    case .coded:
      if abs(b - 128) > 3 {
        problems.append("point \(index) is not the eye's colour: \(Int(r)), \(Int(g)), \(b)")
        continue
      }
      if abs(wantLon) > 172 || abs(wantLat) > 80 {
        continue
      }
      let lon = (r / 255 - 0.5) * 360
      let lat = (g / 255 - 0.5) * 180
      let error = max(abs(wrapDegrees(lon - wantLon)) * cos(wantLat * Double.pi / 180), abs(lat - wantLat))
      worst = max(worst, error)
      if error > tolerance {
        problems.append(
          String(format: "point %d shows (%.1f, %.1f), the sphere (%.1f, %.1f)", index, lon, lat, wantLon, wantLat))
      }
    case .either:
      break
    }
  }
  check(problems.isEmpty, "\(name): " + (problems.isEmpty ? String(format: "worst %.2f degrees", worst) : problems.joined(separator: "; ")))
}

// 7. SetProjection's setup
let full360 = projectionArguments()
let (parsed, parsedReason) = SpatialMetalOutput.Setup.projection(from: full360)
check(parsed?.projection == true && parsed?.layout == SpatialMetalLayout.none && parsed?.equirect == true,
  "kind 0 is drawn: an equirectangular frame through the viewport alone (\(parsedReason ?? "ok"))")
let (vr180Parsed, _) = SpatialMetalOutput.Setup.projection(from: projectionArguments(eye: [0, 0, 0.5, 1], crop: [0.25, 0, 0.5, 1]))
check(
  vr180Parsed?.eye == SIMD4<Float>(0, 0, 0.5, 1) && vr180Parsed?.crop == SIMD4<Float>(0.25, 0, 0.5, 1),
  "the eye and the part of the sphere of a VR180 eye: \(String(describing: vr180Parsed?.eye)), \(String(describing: vr180Parsed?.crop))")
var numbersArguments = full360
numbersArguments["eye"] = [NSNumber(value: 0.0), NSNumber(value: 0.5), NSNumber(value: 1.0), NSNumber(value: 0.5)]
check(SpatialMetalOutput.Setup.projection(from: numbersArguments).setup?.eye == SIMD4<Float>(0, 0.5, 1, 0.5), "a rectangle of numbers")
// Patch 22: kinds 1 and 2 are drawn (section 16 below); the flat film of the headset view is not
for kind in [4] {
  let (refused, why) = SpatialMetalOutput.Setup.projection(from: projectionArguments(kind: kind))
  check(refused == nil && (why ?? "").contains("not on this system yet"), "kind \(kind) answered with its reason: \(why ?? "none")")
}
if let full = SpatialMetalOutput.Setup.projection(from: projectionArguments(maxFrameWidth: 8192, maxFramePixels: 8192 * 4096)).setup,
  let tier2880 = parsed
{
  let fullMade = SpatialMetalOutput.make(setup: full, viewpoint: nil).0
  let smallMade = SpatialMetalOutput.make(setup: tier2880, viewpoint: nil).0
  let eightK = CGSize(width: 8192, height: 4096)
  check(fullMade?.frameSize(video: eightK) == eightK, "the full tier draws an 8K frame at its size: \(String(describing: fullMade?.frameSize(video: eightK)))")
  check(
    smallMade?.frameSize(video: eightK) == CGSize(width: 2880, height: 1440),
    "the 2880 tier caps it: \(String(describing: smallMade?.frameSize(video: eightK)))")
  check(fullMade?.outputSize(frame: eightK) == CGSize(width: 320, height: 180), "the output is the box Dart gives")
}

// 8. A projection makes the viewport alone
if let mono = projectionOutput(full360) {
  check(
    mono.renderer.pipelineNames == ["spatialPassthroughFragment", "spatialViewportFragment"],
    "a projection makes the viewport and the passthrough only: \(mono.renderer.pipelineNames)")
  check(mono.renderer.error.isEmpty, "and nothing failed: \(mono.renderer.error)")
}

// 9. A 360 frame coded by direction: five views, the sphere wraps behind the viewer
let sphereFrame = makeFrame(width: 512, height: 256) { sphereColour($0, $1, 512, 256) }
if let mono = projectionOutput(full360) {
  for (yaw, pitch, fov) in [(0.0, 0.0, 90.0), (90, 0, 90), (170, 0, 90), (30, 30, 90), (-120, -25, 70)] {
    let drawn = drawView(mono, sphereFrame, yaw: Float(yaw), pitch: Float(pitch), fov: Float(fov))
    checkProbe("360, view (\(yaw), \(pitch), \(fov))", drawn, yaw: yaw, pitch: pitch, fov: fov)
    if let buffer = drawn.buffer {
      let all = pixels(buffer)
      let off = all.rgb.filter { abs($0.2 - 128) > 3 }.count
      check(
        off == 0,
        "360, view (\(yaw), \(pitch), \(fov)): every pixel shows the sphere, none black (\(off) off\(off == 0 ? "" : ": " + offRows(buffer) { abs($0.2 - 128) > 3 }))")
    }
  }
  let stats = mono.stats(probe: false)
  for key in [
    "enabled", "frames", "redraws", "failed", "frameMs", "redrawMs", "lockedMs", "frameWidth", "frameHeight",
    "outputWidth", "outputHeight", "glRenderer", "copiedFrames", "frameSource", "texelsPerPixel",
  ] {
    check(stats[key] != nil, "the stats give \(key)")
  }
  check((stats["glRenderer"] as? String ?? "").hasPrefix("Metal ("), "the renderer is named Metal (\(stats["glRenderer"] ?? "-"))")
}

// 10. VR180 side by side: the left eye covers the front half of the sphere, the right eye is another colour
let vr180Frame = makeFrame(width: 512, height: 256) { x, y in
  if x >= 256 { return (40, 200, 230) }
  return directionColour(longitude: -90 + (Double(x) + 0.5) / 256 * 180, latitude: 90 - (Double(y) + 0.5) / 256 * 180)
}
if let vr180 = projectionOutput(projectionArguments(eye: [0, 0, 0.5, 1], crop: [0.25, 0, 0.5, 1])) {
  let halfSphere: (Double, Double) -> Expect = { lon, _ in abs(lon) < 87 ? .coded : (abs(lon) > 93 ? .black : .either) }
  for (yaw, pitch, fov) in [(0.0, 0.0, 90.0), (40, 20, 90), (-30, -40, 80), (180, 0, 60), (120, 10, 90)] {
    let drawn = drawView(vr180, vr180Frame, yaw: Float(yaw), pitch: Float(pitch), fov: Float(fov))
    checkProbe("VR180, view (\(yaw), \(pitch), \(fov))", drawn, yaw: yaw, pitch: pitch, fov: fov, expect: halfSphere)
    if let buffer = drawn.buffer {
      let right = pixels(buffer).rgb.filter { $0.2 > 160 }.count
      check(right == 0, "VR180, view (\(yaw), \(pitch), \(fov)): nothing of the right eye (\(right) pixels)")
    }
  }
}

// 11. A top and bottom 3D 360 frame: the top (left) eye on the whole sphere, the bottom eye magenta
let topBottomFrame = makeFrame(width: 256, height: 256) { x, y in
  y >= 128 ? (230, 40, 230) : sphereColour(x, y, 256, 128)
}
if let topBottom = projectionOutput(projectionArguments(eye: [0, 0, 1, 0.5])) {
  for (yaw, pitch, fov) in [(0.0, 0.0, 90.0), (170, 0, 90), (0, -60, 90), (45, 65, 90)] {
    for sharp in [true, false] {
      let drawn = drawView(topBottom, topBottomFrame, yaw: Float(yaw), pitch: Float(pitch), fov: Float(fov), sharp: sharp)
      checkProbe("3D 360 top and bottom, view (\(yaw), \(pitch), \(fov)), sharp \(sharp)", drawn, yaw: yaw, pitch: pitch, fov: fov)
      if let buffer = drawn.buffer {
        let off = pixels(buffer).rgb.filter { abs($0.2 - 128) > 3 }.count
        check(
          off == 0,
          "3D 360, view (\(yaw), \(pitch), \(fov)), sharp \(sharp): the top eye only, the poles included (\(off) off\(off == 0 ? "" : ": " + offRows(buffer) { abs($0.2 - 128) > 3 }))")
      }
    }
  }
}

// 12. The sharper filter at rest: a black and white edge at longitude 0, magnified
let edgeFrame = makeFrame(width: 256, height: 128) { x, _ in x < 128 ? (0, 0, 0) : (255, 255, 255) }
if let edge = projectionOutput(projectionArguments(width: 256, height: 256)) {
  func steepest(_ row: [Int]) -> Int {
    var best = 0
    for index in 1..<max(row.count, 1) {
      best = max(best, abs(Int(row[index] & 0xff) - Int(row[index - 1] & 0xff)))
    }
    return best
  }
  let moving = drawView(edge, edgeFrame, yaw: 0, pitch: 0, fov: 60, sharp: false)
  let resting = drawView(edge, edgeFrame, yaw: 0, pitch: 0, fov: 60, sharp: true)
  let texels = resting.stats["texelsPerPixel"] as? Double ?? 0
  let want = Double(SpatialMetalRenderer.texelsPerPixel(frameWidth: 256, eye: SpatialMetalRenderer.wholeFrame, crop: SpatialMetalRenderer.wholeFrame, fovDegrees: 60, outputHeight: 256))
  check(abs(texels - want) < 0.001 && texels < 1.25, String(format: "a magnified view: %.3f texels a pixel (renderer C's formula %.3f)", texels, want))
  let movingStep = steepest(moving.row)
  let restingStep = steepest(resting.row)
  check(
    Double(restingStep) > 1.15 * Double(movingStep),
    "at rest Catmull-Rom draws a steeper edge than bilinear while moving: \(restingStep) against \(movingStep) a pixel")
}

// 13. An 8192 x 4096 frame shrunk into a 640 x 360 view: four reads at rest, against the shimmer of one bilinear read
var noiseState: UInt32 = 20261205
let noiseFrame = makeFrame(width: 8192, height: 4096) { _, _ in
  noiseState = noiseState &* 1_103_515_245 &+ 12345
  let value: UInt8 = (noiseState >> 16) & 1 == 0 ? 0 : 255
  return (value, value, value)
}
if let shrunk = projectionOutput(projectionArguments(maxFrameWidth: 8192, maxFramePixels: 8192 * 4096, width: 640, height: 360)) {
  func spread(_ buffer: CVPixelBuffer?) -> Double {
    guard let buffer else { return -1 }
    let values = pixels(buffer).rgb.map { Double($0.1) }
    let mean = values.reduce(0, +) / Double(max(values.count, 1))
    return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(max(values.count, 1))).squareRoot()
  }
  let moving = drawView(shrunk, noiseFrame, yaw: 20, pitch: 10, fov: 90, sharp: false)
  let movingSpread = spread(moving.buffer)
  let start = CFAbsoluteTimeGetCurrent()
  let resting = drawView(shrunk, noiseFrame, yaw: 20, pitch: 10, fov: 90, sharp: true)
  let milliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000
  let restingSpread = spread(resting.buffer)
  let texels = resting.stats["texelsPerPixel"] as? Double ?? 0
  check(abs(texels - 8192 / (2 * Double.pi) / 180) < 0.05, String(format: "8192 texels around the sphere in 360 lines of 90 degrees: %.2f texels a pixel", texels))
  check(
    restingSpread > 0 && restingSpread < 0.75 * movingSpread,
    String(format: "an 8K frame shrunk, at rest: the four reads spread %.1f against %.1f for one read", restingSpread, movingSpread))
  check(
    (resting.stats["frameWidth"] as? Int) == 8192 && (resting.stats["frameHeight"] as? Int) == 4096,
    "the 8K frame read at its size by \(device.name)")
  print(String(format: "an 8192 x 4096 frame to a 640 x 360 view at rest: %.1f ms with the probe on %@", milliseconds, device.name))
}

// 14. mpv's own pixel buffers are read without a copy; a plain buffer is copied, and counted
if let copies = projectionOutput(full360) {
  let size = CGSize(width: 512, height: 256)
  // drawView reads the stats after its draw: the counts of that draw alone
  let software = TextureSWContext(size: size).pixelBuffer
  fill(software) { sphereColour($0, $1, 512, 256) }
  let drawnSoftware = drawView(copies, software, yaw: 0, pitch: 0, fov: 90)
  let hardware = OpenGLHelpers.createPixelBuffer(size)
  fill(hardware) { sphereColour($0, $1, 512, 256) }
  let drawnHardware = drawView(copies, hardware, yaw: 0, pitch: 0, fov: 90)
  let plain = makeFrame(width: 512, height: 256, ioSurface: false) { sphereColour($0, $1, 512, 256) }
  let drawnPlain = drawView(copies, plain, yaw: 0, pitch: 0, fov: 90)
  for (name, drawn, want) in [
    ("TextureSW's pixel buffer is read without a copy", drawnSoftware, 0),
    ("TextureHW's pixel buffer is read without a copy", drawnHardware, 0),
    ("a buffer that is no IOSurface is copied, and counted", drawnPlain, 1),
  ] {
    let counted = drawn.stats["copiedFrames"] as? Int ?? -1
    check(counted == want, "\(name) (\(counted) copied)")
    checkProbe("the view of that buffer", drawn, yaw: 0, pitch: 0, fov: 90)
  }
}

// MARK: - Immuch360, patch 22: renderer C's stitches of the raw 360 cameras (kinds 1 and 2)

// 15. SetProjection's arguments as Flutter's codec gives them: each typed list read by its element type (an Int64List
// or an Int32List of an even length are no Float64List), and the nested map of the uniforms unpacked too
struct FakeTypedList {
  let data: Data
  let type: ProjectionTypedList
}
func typedOf(_ value: Any) -> (data: Data, type: ProjectionTypedList)? {
  guard let list = value as? FakeTypedList else { return nil }
  return (list.data, list.type)
}
func bytes<T>(_ values: [T]) -> Data { values.withUnsafeBufferPointer { Data(buffer: $0) } }
let unpacked = ProjectionArguments.unpack(
  [
    "eye": FakeTypedList(data: bytes([0.0, 0.0, 0.5, 1.0]), type: .float64),
    "times": FakeTypedList(data: bytes([Int64(40_000), Int64(80_000)]), type: .int64),
    "slots": FakeTypedList(data: bytes([Int32(3), Int32(4)]), type: .int32),
    "half": FakeTypedList(data: bytes([Float(0.25), Float(0.5)]), type: .float32),
    "raw": FakeTypedList(data: bytes([UInt8](repeating: 7, count: 16)), type: .uInt8),
    "uniforms": ["uSquare": FakeTypedList(data: bytes([384.0]), type: .float64)] as [String: Any],
    "kind": NSNumber(value: 1),
  ],
  typed: typedOf)
check((unpacked["eye"] as? [Double]) == [0, 0, 0.5, 1], "a Float64List as doubles: \(String(describing: unpacked["eye"]))")
check((unpacked["times"] as? [Int]) == [40_000, 80_000], "an Int64List as whole numbers, not doubles: \(String(describing: unpacked["times"]))")
check((unpacked["slots"] as? [Int]) == [3, 4], "an Int32List of an even length as whole numbers: \(String(describing: unpacked["slots"]))")
check((unpacked["half"] as? [Double]) == [0.25, 0.5], "a Float32List as doubles: \(String(describing: unpacked["half"]))")
check(unpacked["raw"] is FakeTypedList, "a Uint8List left as it is: \(String(describing: unpacked["raw"]))")
check(
  ((unpacked["uniforms"] as? [String: Any])?["uSquare"] as? [Double]) == [384],
  "the nested map of the uniforms unpacked: \(String(describing: unpacked["uniforms"]))")
check((unpacked["kind"] as? NSNumber)?.intValue == 1, "a number left as it is")

/// The frame of the stitch fixtures at (x, y) of a frame [w] x [h]: red across, green down, blue a triangle wave along
/// x + 2y; linux/test/stitch_reference.cc computes the same with the same integers
func stitchPattern(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> (UInt8, UInt8, UInt8) {
  let t = (x + 2 * y) % 64
  let wave = (t < 32 ? t : 64 - t) * 8
  return (UInt8(x * 255 / (w - 1)), UInt8(y * 255 / (h - 1)), UInt8(min(255, wave)))
}

struct StitchView {
  var name = ""
  var yaw: Float = 0
  var pitch: Float = 0
  var fov: Float = 90
  var sharp = true
  var width = 0
  var height = 0
}

struct StitchFixture {
  var name = ""
  var kind = 0
  var tracks = 1
  var enabled: [Double] = [1, 1]
  var frameWidth = 0
  var frameHeight = 0
  var uniforms: [String: [Double]] = [:]
  /// Patch 23: the correction of a stabilised frame (w, x, y, z), empty for none
  var correction: [Double] = []
}

/// The views and fixtures of common/renderer/test/stitch_fixtures.txt (test/sphere/stitch_fixtures_test.dart writes it)
func readStitchFixtures(_ path: String) -> ([StitchView], [StitchFixture]) {
  guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return ([], []) }
  var views: [StitchView] = []
  var fixtures: [StitchFixture] = []
  for line in text.split(separator: "\n") {
    let words = line.split(separator: " ").map(String.init)
    guard let head = words.first, !head.hasPrefix("#") else { continue }
    switch head {
    case "view" where words.count == 8:
      views.append(
        StitchView(
          name: words[1], yaw: Float(words[2]) ?? 0, pitch: Float(words[3]) ?? 0, fov: Float(words[4]) ?? 90,
          sharp: words[5] != "0", width: Int(words[6]) ?? 0, height: Int(words[7]) ?? 0))
    case "fixture" where words.count == 2:
      fixtures.append(StitchFixture(name: words[1]))
    case "kind" where words.count == 2: fixtures[fixtures.count - 1].kind = Int(words[1]) ?? 0
    case "tracks" where words.count == 2: fixtures[fixtures.count - 1].tracks = Int(words[1]) ?? 1
    case "enabled" where words.count == 3: fixtures[fixtures.count - 1].enabled = words[1...].map { Double($0) ?? 1 }
    case "frame" where words.count == 3:
      fixtures[fixtures.count - 1].frameWidth = Int(words[1]) ?? 0
      fixtures[fixtures.count - 1].frameHeight = Int(words[2]) ?? 0
    case "uniform" where words.count >= 3:
      fixtures[fixtures.count - 1].uniforms[words[1]] = words[2...].map { Double($0) ?? .nan }
    case "correction" where words.count == 5:
      fixtures[fixtures.count - 1].correction = words[1...].map { Double($0) ?? .nan }
    default: break
    }
  }
  return (views, fixtures)
}

/// SetProjection's arguments of a stitch fixture, as the plugin hands them over once unpacked
func stitchArguments(_ fixture: StitchFixture, width: Int, height: Int, maxFrameWidth: Int = 8192,
                     maxFramePixels: Int = 8192 * 4096) -> [String: Any] {
  var arguments = projectionArguments(
    kind: fixture.kind, maxFrameWidth: maxFrameWidth, maxFramePixels: maxFramePixels, width: width, height: height)
  arguments["tracks"] = NSNumber(value: fixture.tracks)
  arguments["streamsEnabled"] = fixture.enabled
  arguments["uniforms"] = fixture.uniforms
  return arguments
}

func patternFrame(_ width: Int, _ height: Int) -> CVPixelBuffer {
  makeFrame(width: width, height: height) { stitchPattern($0, $1, width, height) }
}

/// The RGB bytes of a BGRA buffer, rows from the top
func rgbBytes(_ buffer: CVPixelBuffer) -> [UInt8] {
  pixels(buffer).rgb.flatMap { [UInt8($0.0), UInt8($0.1), UInt8($0.2)] }
}

func writePpm(_ path: String, _ width: Int, _ height: Int, _ rgb: [UInt8]) {
  var data = Data("P6\n\(width) \(height)\n255\n".utf8)
  data.append(contentsOf: rgb)
  FileManager.default.createFile(atPath: path, contents: data)
}

func readPpm(_ path: String) -> (width: Int, height: Int, rgb: [UInt8])? {
  guard let data = FileManager.default.contents(atPath: path) else { return nil }
  // "P6\n<w> <h>\n255\n" then the pixels
  var fields: [String] = []
  var index = 0
  var field = ""
  while fields.count < 4, index < data.count {
    let byte = data[index]
    index += 1
    if byte == 0x20 || byte == 0x0a {
      if !field.isEmpty { fields.append(field) }
      field = ""
    } else {
      field.append(Character(UnicodeScalar(byte)))
    }
  }
  guard fields.count == 4, fields[0] == "P6", let width = Int(fields[1]), let height = Int(fields[2]),
    data.count - index == width * height * 3
  else { return nil }
  return (width, height, [UInt8](data[index...]))
}

/// The share of pixels at most 3 a channel: black
func blackShare(_ rgb: [UInt8]) -> Double {
  var black = 0
  for i in stride(from: 0, to: rgb.count, by: 3) where rgb[i] < 4 && rgb[i + 1] < 4 && rgb[i + 2] < 4 {
    black += 1
  }
  return Double(black) / Double(max(1, rgb.count / 3))
}

/// The mean difference of two pictures over every channel of every pixel, and the share of pixels whose largest
/// difference is above [far]
func compare(_ a: [UInt8], _ b: [UInt8], far: Int = 24) -> (mean: Double, farShare: Double, worst: Int) {
  guard a.count == b.count, !a.isEmpty else { return (.infinity, 1, 255) }
  var sum = 0
  var farPixels = 0
  var worst = 0
  for i in stride(from: 0, to: a.count, by: 3) {
    var largest = 0
    for c in 0..<3 {
      let d = abs(Int(a[i + c]) - Int(b[i + c]))
      sum += d
      largest = max(largest, d)
    }
    worst = max(worst, largest)
    if largest > far { farPixels += 1 }
  }
  return (Double(sum) / Double(a.count), Double(farPixels) / Double(a.count / 3), worst)
}

/// The stabilisation of a player on, with a table of one frame at time 0 whose correction is [quaternion], and the frame
/// kept at time-pos 0 (as a paused frame drawn before the table came)
func stabilizationAtZero(_ quaternion: [Double]) -> SpatialMetalStabilization {
  let stabilization = SpatialMetalStabilization()
  let (change, reason) = StabilizationChange.of([
    "enabled": NSNumber(value: true), "table": NSNumber(value: true), "timesUs": [0], "corrections": quaternion,
  ])
  check(change?.table != nil, "the table of a correction \(quaternion): \(reason ?? "taken")")
  if let change {
    stabilization.apply(change)
  }
  stabilization.frameKept(
    StabilizationReads(
      timePos: { 0 }, containerFps: { nil }, targetTime: { 0 }, now: { 0 }, speed: { nil }))
  return stabilization
}

/// The Metal pictures of [fixture] at [views], drawn as the plugin draws a stitch: SetProjection's setup, then a view
/// and a frame of mpv in an IOSurface pixel buffer; nil for a view not drawn
func drawStitch(_ fixture: StitchFixture, _ views: [StitchView], frame: CVPixelBuffer? = nil) -> [String: [UInt8]] {
  var drawn: [String: [UInt8]] = [:]
  let source = frame ?? patternFrame(fixture.frameWidth, fixture.frameHeight)
  var outputs: [String: SpatialMetalOutput] = [:]
  for view in views {
    let box = "\(view.width)x\(view.height)"
    if outputs[box] == nil {
      let (setup, reason) = SpatialMetalOutput.Setup.projection(
        from: stitchArguments(fixture, width: view.width, height: view.height))
      guard let setup else {
        check(false, "\(fixture.name): the stitch is set up (\(reason ?? "no reason"))")
        return drawn
      }
      let (made, why) = SpatialMetalOutput.make(setup: setup, viewpoint: nil)
      guard let made else {
        check(false, "\(fixture.name): a stitch output (\(why))")
        return drawn
      }
      made.frameSource = "test"
      // Patch 23: a fixture turned by a stabilisation correction, as the video output gives it: a table of that one
      // frame, on, and the frame kept at time 0
      if !fixture.correction.isEmpty {
        made.stabilization = stabilizationAtZero(fixture.correction)
      }
      outputs[box] = made
    }
    let output = outputs[box]!
    let result = drawView(output, source, yaw: view.yaw, pitch: view.pitch, fov: view.fov, sharp: view.sharp)
    guard let buffer = result.buffer, result.width == view.width, result.height == view.height else {
      check(false, "\(fixture.name)-\(view.name): drawn at \(view.width) x \(view.height) (\(result.width) x \(result.height))")
      continue
    }
    drawn[view.name] = rgbBytes(buffer)
  }
  return drawn
}

// 15b. The uniforms of a stitch as Metal reads them: the Swift structure laid out as ProjectionStitchUniforms of
// ProjectionShaders.metal (float3x3 three columns of 16 bytes, float4), and a list of the wrong size left out, as
// OpenGL refuses a glUniform of the wrong size
let layout: [(String, Int?)] = [
  ("uViewToSphere", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uViewToSphere)),
  ("uTanFov", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uTanFov)),
  ("view", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.view)),
  ("streams", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.streams)),
  ("stabilize", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.stabilize)),
  ("uCorrection", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uCorrection)),
  ("uViewToLens0", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uViewToLens0)),
  ("uViewToLens1", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uViewToLens1)),
  ("uIntr0", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uIntr0)),
  ("uIntr1", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uIntr1)),
  ("uK0", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uK0)),
  ("uK1", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uK1)),
  ("uX0", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uX0)),
  ("uX1", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uX1)),
  ("uRegion0", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uRegion0)),
  ("uRegion1", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uRegion1)),
  ("lenses", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.lenses)),
  ("model", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.model)),
  ("uTheta", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uTheta)),
  ("uViewToCamera", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uViewToCamera)),
  ("uFace", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uFace)),
  ("uFaceSlot", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uFaceSlot)),
  ("uEac", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.uEac)),
  ("eac", MemoryLayout.offset(of: \SpatialMetalStitchUniforms.eac)),
  ("end", MemoryLayout<SpatialMetalStitchUniforms>.stride),
]
let metalLayout = SpatialMetalStitchUniforms.metalOffsets
check(
  layout.map { $0.0 } == metalLayout.map { $0.0 } && zip(layout, metalLayout).allSatisfy { $0.1 == $1.1 },
  "the uniforms of a stitch laid out as Metal reads them: \(layout.map { "\($0.0) \($0.1 ?? -1)" }.joined(separator: ", "))")
let wrongSize = SpatialMetalStitch(
  kind: 1, tracks: 2, enabled: SIMD2(1, 0), uniforms: ["uSquare": [384], "uTheta": [1, 2, 3, 4], "uIntr0": [1, 2, 3, 4]]
).baseUniforms()
check(
  wrongSize.model.y == 384 && wrongSize.uTheta == SIMD4<Float>() && wrongSize.uIntr0 == SIMD4<Float>(1, 2, 3, 4)
    && wrongSize.streams == SIMD4<Float>(2, 1, 0, 0),
  "the uniforms set by name, a list of the wrong size left out (\(wrongSize.uTheta)), the streams \(wrongSize.streams)")

// 16. The setup of the stitches: kinds 1 and 2 drawn, with their streams and uniforms; the flat film of the headset
// view and two players for one raw file still refused
let fixturesPath = ProcessInfo.processInfo.environment["STITCH_FIXTURES"] ?? "../common/renderer/test/stitch_fixtures.txt"
let (stitchViews, stitchFixtures) = readStitchFixtures(fixturesPath)
check(stitchViews.count >= 8 && stitchFixtures.count >= 6, "the stitch fixtures of \(fixturesPath): \(stitchViews.count) views, \(stitchFixtures.count) fixtures")
for fixture in stitchFixtures {
  let (setup, reason) = SpatialMetalOutput.Setup.projection(from: stitchArguments(fixture, width: 480, height: 270))
  check(setup?.projection == true, "\(fixture.name) (kind \(fixture.kind)) is drawn: \(reason ?? "set up")")
}
check(
  SpatialMetalOutput.Setup.projection(from: projectionArguments(kind: 4)).setup == nil,
  "kind 4 (the flat film of the headset view) still answered not ok")
if let fisheye = stitchFixtures.first(where: { $0.kind == 1 }) {
  var paired = stitchArguments(fisheye, width: 480, height: 270)
  paired["partnerStream"] = NSNumber(value: true)
  let (refused, why) = SpatialMetalOutput.Setup.projection(from: paired)
  check(refused == nil && (why ?? "").contains("two players"), "two players for one raw file answered not ok: \(why ?? "none")")
}

// 17. Every fixture at every view against renderer C's picture of the same frame and view, drawn by Mesa's llvmpipe
// (linux/test/stitch_reference.cc, the reference job of the CI). The port is line by line, so the pictures must be
// the same but for the rounding of two GPUs: a mean difference of at most 1.5 of 255 over every channel of every
// pixel, and at most 0.5 % of the pixels more than 24 apart (a seam between two lenses or faces decided the other
// way at a pixel). A wrong lens, face, axis or filter moves the mean by tens.
let stitchOut = ProcessInfo.processInfo.environment["STITCH_OUT"] ?? NSTemporaryDirectory() + "stitch-metal"
try? FileManager.default.createDirectory(atPath: stitchOut, withIntermediateDirectories: true)
let referenceFolder = ProcessInfo.processInfo.environment["STITCH_REFERENCE"]
var metalPictures: [String: [String: [UInt8]]] = [:]
var comparisons: [String] = []
for fixture in stitchFixtures {
  let drawn = drawStitch(fixture, stitchViews)
  metalPictures[fixture.name] = drawn
  for view in stitchViews {
    guard let picture = drawn[view.name] else { continue }
    let name = "\(fixture.name)-\(view.name)"
    writePpm("\(stitchOut)/\(name).ppm", view.width, view.height, picture)
    guard let referenceFolder else { continue }
    guard let reference = readPpm("\(referenceFolder)/\(name).ppm"), reference.width == view.width,
      reference.height == view.height
    else {
      check(false, "\(name): the Linux picture in \(referenceFolder)")
      continue
    }
    let (mean, farShare, worst) = compare(picture, reference.rgb)
    let line = String(
      format: "%@: Metal against llvmpipe, mean difference %.3f, %.3f %% of the pixels more than 24 apart (worst %d)",
      name, mean, 100 * farShare, worst)
    comparisons.append(line)
    check(mean <= 1.5 && farShare <= 0.005, line)
  }
}
if referenceFolder == nil {
  print("note: no STITCH_REFERENCE, the Metal pictures are written to \(stitchOut) and not compared with Linux")
}
let comparisonReport = comparisons.joined(separator: "\n") + "\n"
FileManager.default.createFile(atPath: "\(stitchOut)/comparison.txt", contents: Data(comparisonReport.utf8))

// 18. Two streams stacked in one frame read through uTracks: the same picture as the regions of a side by side frame
// (the route sends the second form for a stacked fisheye pair, the first for the EAC tracks)
if let stacked = stitchFixtures.first(where: { $0.name == "osmo360-kb-stacked" }),
  let sideBySide = metalPictures[stacked.name]
{
  var twoTracks = stacked
  twoTracks.tracks = 2
  twoTracks.uniforms["uRegion0"] = [0, 0, 1, 1]
  twoTracks.uniforms["uRegion1"] = [0, 0, 1, 1]
  twoTracks.uniforms["uTexOf0"] = [0]
  twoTracks.uniforms["uTexOf1"] = [1]
  let drawn = drawStitch(twoTracks, stitchViews)
  for view in stitchViews {
    guard let a = drawn[view.name], let b = sideBySide[view.name] else {
      check(false, "two tracks, \(view.name): drawn")
      continue
    }
    let (mean, farShare, worst) = compare(a, b)
    check(
      mean <= 0.25 && farShare <= 0.001,
      String(format: "two tracks against the side by side regions, %@: mean %.3f, far %.3f %% (worst %d)", view.name, mean, 100 * farShare, worst))
  }
}

// 19. One lens decoded (uEnabled 1, 0): the half of the sphere of the other lens black, the rest seen; one EAC track:
// its three faces (left, front, right) seen, the back black (a wide view ahead also reaches the top and bottom faces
// of the other track: at most half of it black)
for (name, seenView, blackView, seenAtMost) in [
  ("osmo360-kb-one-lens", "behind", "ahead", 0.01), ("gopro-max-eac-one-track", "ahead", "behind", 0.5),
] {
  guard let pictures = metalPictures[name], let seen = pictures[seenView], let black = pictures[blackView] else {
    check(false, "\(name): drawn")
    continue
  }
  check(
    blackShare(seen) < seenAtMost && blackShare(black) > 0.95,
    String(format: "%@: %@ seen (%.1f %% black), %@ black (%.1f %%)", name, seenView, 100 * blackShare(seen), blackView, 100 * blackShare(black)))
}

// 20. The stats of a stitch: renderer C's shape, and its texels per pixel (two lenses across the frame's width)
if let x3 = stitchFixtures.first(where: { $0.name == "x3-mei-sbs" }),
  let setup = SpatialMetalOutput.Setup.projection(from: stitchArguments(x3, width: 480, height: 270)).setup,
  let output = SpatialMetalOutput.make(setup: setup, viewpoint: nil).0
{
  output.frameSource = "test"
  let drawn = drawView(output, patternFrame(1024, 512), yaw: 20, pitch: 0, fov: 90)
  let want = 1024 / (2 * Double.pi) / (270 / (2 * tan(Double.pi / 4)))
  let texels = drawn.stats["texelsPerPixel"] as? Double ?? 0
  check(abs(texels - want) < 0.001, String(format: "a stitch's texels per pixel, renderer C's: %.4f (%.4f)", texels, want))
  check(drawn.probe.count == 5 && drawn.probe.allSatisfy { ($0 >> 24) & 0xff == 255 }, "the probe of a stitch")
  check((drawn.stats["glRenderer"] as? String ?? "").hasPrefix("Metal ("), "a stitch drawn by Metal: \(drawn.stats["glRenderer"] ?? "-")")
}

// 21. Wide frames: the widest side this device takes (16384 on an Apple GPU of family 3 or later and on the Mac family
// 2, else 8192); two 5.7K streams stacked (11,520 pixels wide) drawn by a setup that lets them through; a frame wider
// than the device takes is drawn smaller by mpv (the frame cap goes down), never a black picture
var deviceSide = 8192
if #available(macOS 10.15, *), device.supportsFamily(.apple3) || device.supportsFamily(.mac2) {
  deviceSide = 16384
}
var families: [String] = []
if #available(macOS 10.15, *) {
  for (family, name) in [
    (MTLGPUFamily.apple5, "apple5"), (.apple6, "apple6"), (.apple7, "apple7"), (.mac2, "mac2"),
  ] where device.supportsFamily(family) {
    families.append(name)
  }
}
print("\(device.name): families \(families.joined(separator: ", ")), widest texture side \(deviceSide)")
let widest = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: deviceSide, height: 16, mipmapped: false)
check(device.makeTexture(descriptor: widest) != nil, "a texture \(deviceSide) wide on \(device.name)")
// The frame cap of the device, on any projection's setup whose tier lets more through
if let setup = SpatialMetalOutput.Setup.projection(
  from: projectionArguments(maxFrameWidth: 65536, maxFramePixels: 65536 * 16384)
).setup, let output = SpatialMetalOutput.make(setup: setup, viewpoint: nil).0 {
  let stackedSize = CGSize(width: 11520, height: 2880)
  let size = output.frameSize(video: stackedSize)
  check(
    size == stackedSize || deviceSide < 11520,
    "two 5.7K streams stacked are drawn at their size where the device takes it: \(Int(size.width)) x \(Int(size.height))")
  let tooWide = output.frameSize(video: CGSize(width: 2 * deviceSide, height: 2880))
  check(
    tooWide.width <= CGFloat(deviceSide) && tooWide.width >= CGFloat(deviceSide) - 2,
    "a frame twice as wide as the device takes is capped at \(deviceSide): \(Int(tooWide.width)) x \(Int(tooWide.height))")
}
// Two 5.7K streams stacked, stitched with the lenses of the X3 fixture (its regions are fractions of the frame)
if let x3 = stitchFixtures.first(where: { $0.name == "x3-mei-sbs" }) {
  let open = stitchArguments(x3, width: 480, height: 270, maxFrameWidth: 65536, maxFramePixels: 65536 * 16384)
  let (setup, reason) = SpatialMetalOutput.Setup.projection(from: open)
  if let setup, let output = SpatialMetalOutput.make(setup: setup, viewpoint: nil).0 {
    output.frameSource = "test"
    let size = output.frameSize(video: CGSize(width: 11520, height: 2880))
    let start = CFAbsoluteTimeGetCurrent()
    let wide = patternFrame(Int(size.width), Int(size.height))
    let filled = (CFAbsoluteTimeGetCurrent() - start) * 1000
    let drawn = drawView(output, wide, yaw: 0, pitch: 0, fov: 90)
    let picture = drawn.buffer.map(rgbBytes) ?? []
    let frameMs = (drawn.stats["frameMs"] as? [Double])?.last ?? -1
    check(
      drawn.buffer != nil && blackShare(picture) < 0.01 && (drawn.stats["frameWidth"] as? Int) == Int(size.width),
      String(
        format: "an %d x %d frame of two streams stitched, %.1f %% black, drawn in %.1f ms (frame filled in %.0f ms)",
        Int(size.width), Int(size.height), 100 * blackShare(picture), frameMs, filled))
  } else {
    check(false, "the wide stitch is set up: \(reason ?? "no output")")
  }
}

// MARK: - Immuch360, patch 23: the stabilisation of the stitches

// 22. A stitch turned by the correction of its frame (SetStabilization's table, the frame's time): the uCorrection of
// renderer C, K^T of the frame's correction, so the output direction v samples the stitch at K^T v. The fixtures with a
// correction were drawn above and compared with renderer C's pictures of llvmpipe (both harnesses turn them). Here: a
// correction of 90 degrees about the view's y axis shows at each yaw what the stitch without it shows 90 degrees to the
// left (the view right is the plain view ahead, behind is the plain right), an oblique one changes the picture; the
// stats count the views drawn with a correction, none for the switch off or for an equirectangular video; and the
// correction follows the time of the frame mpv draws.
if let turned = metalPictures["x3-mei-sbs-turned"], let plain = metalPictures["x3-mei-sbs"] {
  for (turnedView, plainView) in [("right", "ahead"), ("behind", "right")] {
    guard let a = turned[turnedView], let b = plain[plainView] else {
      check(false, "x3-mei-sbs-turned \(turnedView): drawn")
      continue
    }
    let (mean, farShare, worst) = compare(a, b)
    check(
      mean <= 1.5 && farShare <= 0.005,
      String(
        format: "turned 90 degrees by its correction, the view %@ is the plain view %@: mean %.3f, far %.3f %% (worst %d)",
        turnedView, plainView, mean, 100 * farShare, worst))
  }
  if let a = turned["ahead"], let b = plain["ahead"] {
    let (mean, _, _) = compare(a, b)
    check(mean > 10, String(format: "the correction turns the picture: the view ahead turned against plain, mean %.1f", mean))
  }
} else {
  check(false, "the fixtures x3-mei-sbs and x3-mei-sbs-turned drawn")
}
if let tilted = metalPictures["gopro-max-eac-stacked-tilted"]?["ahead"],
  let plain = metalPictures["gopro-max-eac-stacked"]?["ahead"]
{
  let (mean, _, _) = compare(tilted, plain)
  check(mean > 5, String(format: "an oblique correction of 25 degrees changes the EAC stitch ahead: mean %.1f", mean))
} else {
  check(false, "the fixtures gopro-max-eac-stacked and gopro-max-eac-stacked-tilted drawn")
}
if let x3 = stitchFixtures.first(where: { $0.name == "x3-mei-sbs" }),
  let plainAhead = metalPictures["x3-mei-sbs"]?["ahead"], let plainRight = metalPictures["x3-mei-sbs"]?["right"],
  let setup = SpatialMetalOutput.Setup.projection(from: stitchArguments(x3, width: 480, height: 270)).setup,
  let output = SpatialMetalOutput.make(setup: setup, viewpoint: nil).0
{
  output.frameSource = "test"
  let frame = patternFrame(x3.frameWidth, x3.frameHeight)
  // A table of two frames: none at 0, 90 degrees about y at 1 s; the frame kept at time-pos 0
  let half = (0.5).squareRoot()
  let (change, reason) = StabilizationChange.of([
    "enabled": NSNumber(value: true), "table": NSNumber(value: true), "timesUs": [0, 1_000_000],
    "corrections": [1, 0, 0, 0, half, 0, half, 0],
  ])
  check(change?.table?.count == 2, "a table of two frames: \(reason ?? "taken")")
  let stabilization = SpatialMetalStabilization()
  if let change {
    stabilization.apply(change)
  }
  output.stabilization = stabilization
  var timePos = 0.0
  let reads = StabilizationReads(
    timePos: { timePos }, containerFps: { 30 }, targetTime: { 0 }, now: { 0 }, speed: { 1 })
  stabilization.frameKept(reads)
  var drawn = drawView(output, frame, yaw: 90, pitch: 0, fov: 90)
  var picture = drawn.buffer.map(rgbBytes) ?? []
  var (mean, _, _) = compare(picture, plainRight)
  check(
    mean <= 1.5 && (drawn.stats["stabilizedFrames"] as? Int) == 1 && (drawn.stats["stabilizing"] as? Bool) == true
      && (drawn.stats["frameTime"] as? Double) == 0,
    String(
      format: "the frame at 0 s gets no turn: the view right is the plain right (mean %.3f), stats %@ %@ %@", mean,
      "\(drawn.stats["stabilizedFrames"] ?? "-")", "\(drawn.stats["stabilizing"] ?? "-")",
      "\(drawn.stats["frameTime"] ?? "-")"))
  // mpv draws the frame of 1 s: its time read before the draw, as the video output does
  timePos = 1.0
  stabilization.newFrame(reads)
  drawn = drawView(output, frame, yaw: 90, pitch: 0, fov: 90)
  picture = drawn.buffer.map(rgbBytes) ?? []
  (mean, _, _) = compare(picture, plainAhead)
  check(
    mean <= 1.5 && (drawn.stats["stabilizedFrames"] as? Int) == 1 && (drawn.stats["frameTime"] as? Double) == 1,
    String(format: "the frame at 1 s gets its turn of 90 degrees: the view right is the plain view ahead (mean %.3f)", mean))
  // The switch off: no correction, none counted, the plain picture
  stabilization.apply(StabilizationChange(enabled: false, replaceTable: false, table: nil))
  drawn = drawView(output, frame, yaw: 90, pitch: 0, fov: 90)
  picture = drawn.buffer.map(rgbBytes) ?? []
  (mean, _, _) = compare(picture, plainRight)
  check(
    mean <= 1.5 && (drawn.stats["stabilizedFrames"] as? Int) == 0 && (drawn.stats["stabilizing"] as? Bool) == false,
    String(format: "the switch off: the plain view right (mean %.3f), no view counted as stabilised", mean))
} else {
  check(false, "a stitch output for the stabilisation")
}
// An equirectangular video is not stitched: a table on its player turns nothing and counts nothing (renderer C
// corrects the stitches only)
if let output = projectionOutput(projectionArguments(width: 320, height: 180)) {
  output.stabilization = stabilizationAtZero([(0.5).squareRoot(), 0, (0.5).squareRoot(), 0])
  let frame = makeFrame(width: 512, height: 256) { sphereColour($0, $1, 512, 256) }
  let drawn = drawView(output, frame, yaw: 0, pitch: 0, fov: 90)
  check(
    drawn.buffer != nil && (drawn.stats["stabilizedFrames"] as? Int) == 0,
    "an equirectangular view with a table: no view counted as stabilised (\(drawn.stats["stabilizedFrames"] ?? "-"))")
  checkProbe("an equirectangular view with a table, not turned", drawn, yaw: 0, pitch: 0, fov: 90)
}

if failures > 0 {
  print("\(failures) check(s) failed")
  exit(1)
}
print("every check passed")
