// Immuch360 (IMMUCH360-NOTE.md, patches 20 and 22): the arguments of VideoOutputManager.SetProjection as Flutter's
// standard codec hands them over, made into plain Swift values for the Metal output, which reads no Flutter type (its
// test builds this folder with swiftc alone). MediaKitVideoPlugin gives the bytes and the element type of each typed
// list (FlutterStandardTypedData).

import Foundation

/// The element type of a typed list of the standard codec (FlutterStandardDataType)
enum ProjectionTypedList {
  case uInt8
  case int32
  case int64
  case float32
  case float64
}

enum ProjectionArguments {
  /// [arguments] with their typed lists as [Double] ([typed] gives the bytes of a typed list, nil for any other value)
  static func unpack(_ arguments: [String: Any], typed: (Any) -> (data: Data, type: ProjectionTypedList)?) -> [String: Any] {
    var plain = arguments
    for (key, value) in arguments {
      guard let (data, _) = typed(value) else { continue }
      guard data.count % MemoryLayout<Double>.size == 0 else { continue }
      plain[key] = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
    }
    return plain
  }
}
