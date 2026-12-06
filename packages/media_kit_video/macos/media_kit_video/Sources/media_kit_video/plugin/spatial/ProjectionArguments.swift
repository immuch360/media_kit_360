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
  /// [arguments] with every typed list made a plain list by its element type ([typed] gives the bytes and the type of
  /// a typed list, nil for any other value), in nested maps too (the uniforms of a stitch): a Float64List
  /// or a Float32List as [Double], an Int32List or an Int64List as [Int], a Uint8List left as it is. Patch 22: the
  /// size of a list in bytes says nothing of its type (an Int64List is 8 bytes a value as a Float64List is).
  static func unpack(_ arguments: [String: Any], typed: (Any) -> (data: Data, type: ProjectionTypedList)?) -> [String: Any] {
    var plain: [String: Any] = [:]
    for (key, value) in arguments {
      plain[key] = unpackValue(value, typed: typed)
    }
    return plain
  }

  private static func unpackValue(_ value: Any, typed: (Any) -> (data: Data, type: ProjectionTypedList)?) -> Any {
    if let (data, type) = typed(value) {
      return numbers(data, type) ?? value
    }
    if let map = value as? [String: Any] {
      return unpack(map, typed: typed)
    }
    return value
  }

  /// The values of a typed list of [type] held in [data]; nil for bytes (a Uint8List) and for a size that is no whole
  /// number of values
  static func numbers(_ data: Data, _ type: ProjectionTypedList) -> Any? {
    func values<T>(_: T.Type) -> [T]? {
      let size = MemoryLayout<T>.size
      guard data.count % size == 0 else { return nil }
      return data.withUnsafeBytes { raw in
        (0..<(data.count / size)).map { raw.loadUnaligned(fromByteOffset: $0 * size, as: T.self) }
      }
    }
    switch type {
    case .float64: return values(Double.self)
    case .float32: return values(Float.self)?.map(Double.init)
    case .int32: return values(Int32.self)?.map(Int.init)
    case .int64: return values(Int64.self)?.map(Int.init)
    case .uInt8: return nil
    }
  }
}
