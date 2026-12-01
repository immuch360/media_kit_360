// Immuch360: an addition to the copy of media_kit_video (IMMUCH360-NOTE.md,
// patch 19), under the MIT license of the package (LICENSE).
//
// Renderer C on Linux: the 360 view drawn by the plugin, with the pass that
// Windows draws (common/renderer/projection_renderer.{h,cc}, patches 6 and 16).
// mpv draws each new frame into the renderer's intermediate texture, at the
// video's size capped by the tier Dart asks; the pass draws the view from it
// into the FBO of the texture Flutter shows (TextureGL), at the output size
// Dart gives. A new view, a new stabilisation switch or a probe only marks the
// texture: Flutter then calls TextureGL's populate on its raster thread, which
// draws the view again from the frame kept, without mpv.
//
// Threads: the method calls arrive on the platform thread, the draws run on
// Flutter's raster thread. Every OpenGL call happens with the output's isolated
// context current and the output's |gl_mutex| held (video_output.cc), so the
// context is never current on two threads at once. The state the two threads
// share is behind this class's own mutex.
//
// Not on Linux yet: two players for one raw file (patch 7; their contexts do
// not share textures here), the Spatial passes (patch 17) and the headset view
// (patch 15). A raw file whose lenses are in one frame, or in two tracks
// stacked by lavfi-complex in one player, is stitched as on Windows.

#ifndef PROJECTION_OUTPUT_H_
#define PROJECTION_OUTPUT_H_

#include <flutter_linux/flutter_linux.h>

#include <chrono>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "mpv/client.h"
#include "mpv/render.h"
#include "mpv/render_gl.h"
#include "projection_renderer.h"
#include "stabilization.h"

class LinuxProjection {
 public:
  LinuxProjection() = default;
  ~LinuxProjection() = default;

  // The setup of a SetProjection call (lib/src/projection_output.dart,
  // ProjectionSetup.toArguments); nullopt for "enabled": false.
  static std::optional<ProjectionSetup> SetupOf(FlValue* arguments);

  // The view of a SetView call
  static ProjectionView ViewOf(FlValue* arguments);

  // The table of a SetStabilization call with "table": true: null when the
  // call takes the table away ("timesUs" missing), |reason| set when the
  // table is refused.
  static std::shared_ptr<const stabilization::Table> TableOf(
      FlValue* arguments,
      std::string* reason);

  // Renderer C on (|setup|) or off (nullopt). The isolated context must be
  // current, with the output's |gl_mutex| held. |client_version| is the OpenGL
  // ES version of that context. Answers the map Dart reads
  // (ProjectionResult.fromMap), a new reference.
  FlValue* Configure(std::optional<ProjectionSetup> setup,
                     int32_t client_version);

  // The view, kept for the next draw.
  void SetView(const ProjectionView& view);

  // The stabilisation switch, and a new table (or none) when |table| has a
  // value.
  void SetStabilization(
      bool enabled,
      std::optional<std::shared_ptr<const stabilization::Table>> table);

  // What was drawn since the previous call (ProjectionStats.fromMap), a new
  // reference; |probe| asks for five pixels of the next draw. The caller
  // marks the texture afterwards when |probe|, so that the draw happens.
  FlValue* Stats(bool probe);

  bool enabled() const;

  // The output size of the current setup; false when renderer C is off.
  bool OutputSize(int32_t* width, int32_t* height) const;

  // Draws into |target_framebuffer| (|width| x |height|, the output size):
  // mpv's new frame into the intermediate texture when it has one, then the
  // view. The isolated context must be current with |gl_mutex| held, on
  // Flutter's raster thread. True when the target changed.
  bool Draw(mpv_render_context* render_context,
            mpv_handle* handle,
            GLuint target_framebuffer,
            int32_t width,
            int32_t height);

  // Deletes the renderer's OpenGL objects: the isolated context must be
  // current.
  void Release();

 private:
  struct Counters {
    int64_t frames = 0;
    int64_t redraws = 0;
    int64_t failed = 0;
    int64_t stabilized = 0;
    std::vector<double> frame_ms;
    std::vector<double> redraw_ms;
    std::vector<double> size_ms;
    std::vector<double> mpv_ms;
    std::vector<double> view_ms;
    int32_t frame_width = 0;
    int32_t frame_height = 0;
    double frame_time = -1.0;
    std::string error;
    std::string gl_renderer;
    bool probe_requested = false;
    bool probe_ready = false;
    uint32_t probe[5] = {0, 0, 0, 0, 0};
  };

  std::shared_ptr<const ProjectionSetup> Current() const;
  bool Stabilizing() const;
  double ReadFrameTime(mpv_render_context* render_context, mpv_handle* handle);
  void KnowTimeOfFrameKept(mpv_handle* handle);
  bool CorrectionAt(double frame_time, float out[9]) const;

  mutable std::mutex mutex_;
  // Behind |mutex_|: what Dart asked and what the draws counted
  std::shared_ptr<const ProjectionSetup> projection_;
  ProjectionView view_;
  uint64_t view_generation_ = 0;
  bool stabilization_enabled_ = false;
  std::shared_ptr<const stabilization::Table> stabilization_table_;
  Counters counters_;

  // The OpenGL side, used only with the isolated context current and the
  // output's |gl_mutex| held
  std::unique_ptr<ProjectionRenderer> renderer_;
  uint64_t drawn_generation_ = 0;
  // The stabilisation's time of the frame kept, in seconds; -1 when unknown
  double frame_time_ = -1.0;
  stabilization::FrameClock frame_clock_;
  double frame_period_ = 0.0;
  int frame_period_reads_ = 0;
};

#endif  // PROJECTION_OUTPUT_H_
