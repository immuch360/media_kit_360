import CoreGraphics

#if canImport(Flutter)
  import Flutter
#elseif canImport(FlutterMacOS)
  import FlutterMacOS
#endif

public protocol ResizableTextureProtocol: NSObject, FlutterTexture {
  func resize(_ size: CGSize)
  func render(_ size: CGSize)
  /// Immuch360 (IMMUCH360-NOTE.md, patch 23): the target time of the frame mpv draws next
  /// (mpv_render_context_get_info with MPV_RENDER_PARAM_NEXT_FRAME_INFO), 0 when mpv gives none
  func nextFrameTargetTime() -> Int64
}
