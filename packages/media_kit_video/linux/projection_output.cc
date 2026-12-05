// Immuch360: renderer C on Linux (IMMUCH360-NOTE.md, patch 19); see the
// header. Under the MIT license of the package (LICENSE).

#include "include/media_kit_video/projection_output.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iostream>

#include "include/media_kit_video/mpv_symbols.h"

namespace {

// The intermediate texture's format, as Windows gives it to mpv (GL_RGBA8)
constexpr int kFrameFormat = 0x8058;

// The most durations kept between two reads of the stats
constexpr size_t kMaxTimes = 600;

void Keep(std::vector<double>& times, double value) {
  if (times.size() < kMaxTimes) {
    times.push_back(value);
  }
}

int64_t SteadyNs() {
  return std::chrono::duration_cast<std::chrono::nanoseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

double MillisecondsSince(std::chrono::steady_clock::time_point start) {
  return std::chrono::duration<double, std::milli>(
             std::chrono::steady_clock::now() - start)
      .count();
}

FlValue* Find(FlValue* map, const char* key) {
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(map, key);
}

int64_t ToInt64(FlValue* value, int64_t fallback) {
  if (value == nullptr) {
    return fallback;
  }
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_INT:
      return fl_value_get_int(value);
    case FL_VALUE_TYPE_FLOAT:
      return static_cast<int64_t>(fl_value_get_float(value));
    case FL_VALUE_TYPE_STRING:
      return g_ascii_strtoll(fl_value_get_string(value), nullptr, 10);
    default:
      return fallback;
  }
}

double ToDouble(FlValue* value, double fallback) {
  if (value == nullptr) {
    return fallback;
  }
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_FLOAT:
      return fl_value_get_float(value);
    case FL_VALUE_TYPE_INT:
      return static_cast<double>(fl_value_get_int(value));
    default:
      return fallback;
  }
}

bool ToBool(FlValue* value, bool fallback) {
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) {
    return fallback;
  }
  return fl_value_get_bool(value);
}

// A Float64List, a Float32List or a list of numbers
std::vector<double> ToDoubles(FlValue* value) {
  std::vector<double> values;
  if (value == nullptr) {
    return values;
  }
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_FLOAT_LIST: {
      const double* data = fl_value_get_float_list(value);
      values.assign(data, data + fl_value_get_length(value));
      break;
    }
    case FL_VALUE_TYPE_FLOAT32_LIST: {
      const float* data = fl_value_get_float32_list(value);
      values.assign(data, data + fl_value_get_length(value));
      break;
    }
    case FL_VALUE_TYPE_LIST:
      for (size_t i = 0; i < fl_value_get_length(value); i++) {
        values.push_back(ToDouble(fl_value_get_list_value(value, i), 0.0));
      }
      break;
    default:
      break;
  }
  return values;
}

// An Int64List, an Int32List or a list of numbers
std::vector<int64_t> ToInt64s(FlValue* value) {
  std::vector<int64_t> values;
  if (value == nullptr) {
    return values;
  }
  switch (fl_value_get_type(value)) {
    case FL_VALUE_TYPE_INT64_LIST: {
      const int64_t* data = fl_value_get_int64_list(value);
      values.assign(data, data + fl_value_get_length(value));
      break;
    }
    case FL_VALUE_TYPE_INT32_LIST: {
      const int32_t* data = fl_value_get_int32_list(value);
      values.assign(data, data + fl_value_get_length(value));
      break;
    }
    case FL_VALUE_TYPE_LIST:
      for (size_t i = 0; i < fl_value_get_length(value); i++) {
        values.push_back(ToInt64(fl_value_get_list_value(value, i), 0));
      }
      break;
    default:
      break;
  }
  return values;
}

void CopyFloats(FlValue* value, float* out, size_t size) {
  const auto values = ToDoubles(value);
  if (values.size() == size) {
    for (size_t i = 0; i < size; i++) {
      out[i] = static_cast<float>(values[i]);
    }
  }
}

FlValue* DoubleList(const std::vector<double>& values) {
  FlValue* list = fl_value_new_list();
  for (const auto value : values) {
    fl_value_append_take(list, fl_value_new_float(value));
  }
  return list;
}

// mpv's video-out-params: the frame's size as drawn, rotation applied
std::pair<int64_t, int64_t> VideoParamsSize(mpv_handle* handle) {
  const MpvSymbols* mpv = mpv_symbols();
  mpv_node params{};
  if (mpv == nullptr ||
      mpv->get_property(handle, "video-out-params", MPV_FORMAT_NODE, &params) <
          0) {
    return {0, 0};
  }
  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      const char* key = params.u.list->keys[i];
      const auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        } else if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        } else if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
  }
  mpv->free_node_contents(&params);
  return rotate == 90 || rotate == 270 ? std::make_pair(dh, dw)
                                       : std::make_pair(dw, dh);
}

}  // namespace

std::optional<ProjectionSetup> LinuxProjection::SetupOf(FlValue* arguments) {
  if (!ToBool(Find(arguments, "enabled"), false)) {
    return std::nullopt;
  }
  ProjectionSetup setup;
  setup.kind = static_cast<int32_t>(ToInt64(Find(arguments, "kind"), 0));
  CopyFloats(Find(arguments, "eye"), setup.eye, 4);
  CopyFloats(Find(arguments, "crop"), setup.crop, 4);
  setup.aspect = static_cast<float>(ToDouble(Find(arguments, "aspect"), 0.0));
  setup.tracks = static_cast<int32_t>(ToInt64(Find(arguments, "tracks"), 1));
  CopyFloats(Find(arguments, "streamsEnabled"), setup.enabled, 2);
  FlValue* uniforms = Find(arguments, "uniforms");
  if (uniforms != nullptr && fl_value_get_type(uniforms) == FL_VALUE_TYPE_MAP) {
    for (size_t i = 0; i < fl_value_get_length(uniforms); i++) {
      FlValue* key = fl_value_get_map_key(uniforms, i);
      if (fl_value_get_type(key) != FL_VALUE_TYPE_STRING) {
        continue;
      }
      std::vector<float> values;
      for (const auto value : ToDoubles(fl_value_get_map_value(uniforms, i))) {
        values.push_back(static_cast<float>(value));
      }
      setup.uniforms[fl_value_get_string(key)] = std::move(values);
    }
  }
  setup.max_frame_width = static_cast<int32_t>(
      ToInt64(Find(arguments, "maxFrameWidth"), setup.max_frame_width));
  setup.max_frame_pixels =
      ToInt64(Find(arguments, "maxFramePixels"), setup.max_frame_pixels);
  setup.output_width =
      static_cast<int32_t>(ToInt64(Find(arguments, "outputWidth"), 1));
  setup.output_height =
      static_cast<int32_t>(ToInt64(Find(arguments, "outputHeight"), 1));
  setup.max_output_height = static_cast<int32_t>(
      ToInt64(Find(arguments, "maxOutputHeight"), setup.max_output_height));
  setup.partner_stream = ToBool(Find(arguments, "partnerStream"), false);
  setup.secondary = ToBool(Find(arguments, "secondary"), false);
  return setup;
}

// As Windows' ToSpatialSetup (media_kit_video_plugin.cc): renderer C's kind 0
// draws the frame into the intermediate texture, the passes draw the output
std::optional<ProjectionSetup> LinuxProjection::SpatialSetupOf(
    FlValue* arguments) {
  if (!ToBool(Find(arguments, "enabled"), false)) {
    return std::nullopt;
  }
  ProjectionSetup setup;
  setup.kind = 0;
  setup.max_frame_width =
      static_cast<int32_t>(ToInt64(Find(arguments, "maxFrameWidth"), 3840));
  setup.max_frame_pixels =
      ToInt64(Find(arguments, "maxFramePixels"), 3840LL * 2160LL);
  setup.output_width =
      static_cast<int32_t>(ToInt64(Find(arguments, "outputWidth"), 1));
  setup.output_height =
      static_cast<int32_t>(ToInt64(Find(arguments, "outputHeight"), 1));
  setup.max_output_height = static_cast<int32_t>(
      ToInt64(Find(arguments, "maxOutputHeight"), setup.max_output_height));
  SpatialSetup spatial;
  spatial.layout = static_cast<int32_t>(
      std::clamp<int64_t>(ToInt64(Find(arguments, "layout"), 0), 0, 4));
  spatial.projection = static_cast<int32_t>(
      std::clamp<int64_t>(ToInt64(Find(arguments, "projection"), 0), 0, 1));
  spatial.half_sphere = ToBool(Find(arguments, "halfSphere"), false);
  spatial.quality = static_cast<int32_t>(
      std::clamp<int64_t>(ToInt64(Find(arguments, "quality"), 1), 0, 2));
  spatial.adaptive = ToBool(Find(arguments, "adaptive"), true);
  setup.spatial = spatial;
  return setup;
}

ProjectionView LinuxProjection::ViewOf(FlValue* arguments) {
  ProjectionView view;
  view.yaw = static_cast<float>(ToDouble(Find(arguments, "yaw"), 0.0));
  view.pitch = static_cast<float>(ToDouble(Find(arguments, "pitch"), 0.0));
  view.fov = static_cast<float>(ToDouble(Find(arguments, "fov"), 90.0));
  view.sharp = ToBool(Find(arguments, "sharp"), true);
  return view;
}

std::shared_ptr<const stabilization::Table> LinuxProjection::TableOf(
    FlValue* arguments,
    std::string* reason) {
  auto times = ToInt64s(Find(arguments, "timesUs"));
  if (times.empty()) {
    return nullptr;
  }
  return stabilization::Table::Of(std::move(times),
                                  ToDoubles(Find(arguments, "corrections")),
                                  reason);
}

std::shared_ptr<const ProjectionSetup> LinuxProjection::Current() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return projection_;
}

bool LinuxProjection::enabled() const {
  return Current() != nullptr;
}

bool LinuxProjection::OutputSize(int32_t* width, int32_t* height) const {
  const auto setup = Current();
  if (setup == nullptr) {
    return false;
  }
  setup->OutputSize(width, height);
  // Immuch360 (patch 21): a flat stereo video shows one eye's shape inside the
  // box, as Windows' OutputSizeOf; the box while the video's size is unknown
  if (setup->spatial.has_value() && setup->spatial->projection == 0 &&
      handle_ != nullptr) {
    const auto [video_width, video_height] = VideoParamsSize(handle_);
    SpatialRenderer::OutputSize(*setup->spatial, video_width, video_height,
                                *width, *height, width, height);
  }
  return true;
}

FlValue* LinuxProjection::Configure(std::optional<ProjectionSetup> setup,
                                    int32_t client_version) {
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "clientVersion",
                           fl_value_new_int(client_version));
  const auto fail = [result](const std::string& reason) {
    fl_value_set_string_take(result, "ok", fl_value_new_bool(false));
    fl_value_set_string_take(result, "reason",
                             fl_value_new_string(reason.c_str()));
  };
  const auto to_flat = [this]() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      projection_ = nullptr;
      view_generation_++;
    }
    Release();
  };
  if (!setup.has_value()) {
    to_flat();
    fl_value_set_string_take(result, "ok", fl_value_new_bool(true));
    return result;
  }
  if (setup->partner_stream || setup->secondary) {
    // Patch 7 shares the players' textures through ANGLE's share group; the
    // isolated contexts of the Linux outputs share nothing
    fail("two players for one raw file are drawn on Windows only");
    return result;
  }
  if (renderer_ == nullptr) {
    renderer_ = std::make_unique<ProjectionRenderer>();
  }
  // The pass of this kind compiled and linked now: a driver that refuses it
  // refuses the projection with the shader's log, and the page plays flat.
  // Immuch360 (patch 21): the Spatial passes draw the output instead of the
  // view: theirs are compiled instead, all of them, the disparity pass's loops
  // included, and a refusal is the projection's, as on Windows
  const bool spatial = setup->spatial.has_value();
  bool ready = renderer_->Prepare(client_version) &&
               (spatial || renderer_->PrepareProgram(setup->kind));
  std::string reason = renderer_->error();
  if (ready && spatial) {
    if (spatial_renderer_ == nullptr) {
      spatial_renderer_ = std::make_unique<SpatialRenderer>();
    }
    ready = spatial_renderer_->Prepare(client_version) &&
            spatial_renderer_->PreparePrograms();
    reason = spatial_renderer_->error();
  } else if (ready && spatial_renderer_ != nullptr) {
    spatial_renderer_->Release();
    spatial_renderer_.reset();
  }
  fl_value_set_string_take(
      result, "glRenderer",
      fl_value_new_string(renderer_->gl_renderer().c_str()));
  fl_value_set_string_take(result, "spatial", fl_value_new_bool(spatial));
  if (!ready) {
    to_flat();
    fail(reason);
    return result;
  }
  const auto previous = Current();
  if (previous != nullptr &&
      (previous->max_frame_width != setup->max_frame_width ||
       previous->max_frame_pixels != setup->max_frame_pixels)) {
    // Another tier: mpv draws its current frame again at the new size
    renderer_->set_has_frame(false);
  } else if (previous != nullptr && !previous->SameFrameLayout(*setup)) {
    // Another frame layout (the next file of a raw video's fallback chain):
    // the frame kept is the previous file's, not drawn with the new one
    renderer_->set_has_frame(false);
    frame_clock_.Reset();
    frame_period_ = 0.0;
    frame_period_reads_ = 0;
    frame_time_ = -1.0;
  }
  const auto projection =
      std::make_shared<const ProjectionSetup>(std::move(setup.value()));
  {
    std::lock_guard<std::mutex> lock(mutex_);
    projection_ = projection;
    view_generation_++;
    counters_.gl_renderer = renderer_->gl_renderer();
  }
  int32_t width = 1, height = 1;
  OutputSize(&width, &height);
  fl_value_set_string_take(result, "ok", fl_value_new_bool(true));
  fl_value_set_string_take(result, "outputWidth", fl_value_new_int(width));
  fl_value_set_string_take(result, "outputHeight", fl_value_new_int(height));
  return result;
}

void LinuxProjection::SetView(const ProjectionView& view) {
  std::lock_guard<std::mutex> lock(mutex_);
  view_ = view;
  view_generation_++;
}

bool LinuxProjection::SetViewpoint(float viewpoint) {
  std::lock_guard<std::mutex> lock(mutex_);
  // Within the two cameras, as Windows' VideoOutput::SetViewpoint and Dart's
  // SpatialOutput.setViewpoint: the passes blend the two eyes, they do not
  // extrapolate beyond them
  viewpoint_ = std::clamp(viewpoint, 0.0f, 1.0f);
  view_generation_++;
  return projection_ != nullptr && projection_->spatial.has_value();
}

bool LinuxProjection::SetSpatialDebug(bool disparity_map) {
  std::lock_guard<std::mutex> lock(mutex_);
  spatial_debug_ = disparity_map;
  view_generation_++;
  return projection_ != nullptr && projection_->spatial.has_value();
}

void LinuxProjection::SetStabilization(
    bool enabled,
    std::optional<std::shared_ptr<const stabilization::Table>> table) {
  std::lock_guard<std::mutex> lock(mutex_);
  stabilization_enabled_ = enabled;
  if (table.has_value()) {
    stabilization_table_ = std::move(table.value());
  }
  // The frame shown, paused or not, drawn again with or without its
  // correction
  view_generation_++;
}

bool LinuxProjection::Stabilizing() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return stabilization_enabled_ && stabilization_table_ != nullptr;
}

FlValue* LinuxProjection::Stats(bool probe) {
  FlValue* map = fl_value_new_map();
  std::lock_guard<std::mutex> lock(mutex_);
  auto& counters = counters_;
  fl_value_set_string_take(map, "enabled",
                           fl_value_new_bool(projection_ != nullptr));
  fl_value_set_string_take(map, "frames", fl_value_new_int(counters.frames));
  fl_value_set_string_take(map, "redraws", fl_value_new_int(counters.redraws));
  fl_value_set_string_take(map, "failed", fl_value_new_int(counters.failed));
  fl_value_set_string_take(map, "frameMs", DoubleList(counters.frame_ms));
  fl_value_set_string_take(map, "redrawMs", DoubleList(counters.redraw_ms));
  // Nothing waits for a lock while the view is drawn here: Flutter's raster
  // thread draws it itself
  fl_value_set_string_take(map, "lockedMs", fl_value_new_list());
  fl_value_set_string_take(map, "sizeMs", DoubleList(counters.size_ms));
  fl_value_set_string_take(map, "mpvMs", DoubleList(counters.mpv_ms));
  fl_value_set_string_take(map, "viewMs", DoubleList(counters.view_ms));
  fl_value_set_string_take(map, "frameWidth",
                           fl_value_new_int(counters.frame_width));
  fl_value_set_string_take(map, "frameHeight",
                           fl_value_new_int(counters.frame_height));
  if (projection_ != nullptr) {
    int32_t width = 1, height = 1;
    projection_->OutputSize(&width, &height);
    fl_value_set_string_take(map, "outputWidth", fl_value_new_int(width));
    fl_value_set_string_take(map, "outputHeight", fl_value_new_int(height));
  }
  fl_value_set_string_take(map, "error",
                           fl_value_new_string(counters.error.c_str()));
  fl_value_set_string_take(map, "glRenderer",
                           fl_value_new_string(counters.gl_renderer.c_str()));
  fl_value_set_string_take(map, "stabilizedFrames",
                           fl_value_new_int(counters.stabilized));
  fl_value_set_string_take(map, "frameTime",
                           fl_value_new_float(counters.frame_time));
  fl_value_set_string_take(
      map, "stabilizing",
      fl_value_new_bool(stabilization_enabled_ &&
                        stabilization_table_ != nullptr));
  if (counters.probe_ready) {
    FlValue* pixels = fl_value_new_list();
    for (const auto pixel : counters.probe) {
      fl_value_append_take(pixels,
                           fl_value_new_int(static_cast<int64_t>(pixel)));
    }
    fl_value_set_string_take(map, "probe", pixels);
    counters.probe_ready = false;
  }
  counters.frames = 0;
  counters.redraws = 0;
  counters.failed = 0;
  counters.stabilized = 0;
  counters.frame_ms.clear();
  counters.redraw_ms.clear();
  counters.size_ms.clear();
  counters.mpv_ms.clear();
  counters.view_ms.clear();
  if (probe && projection_ != nullptr) {
    counters.probe_requested = true;
    view_generation_++;
  }
  return map;
}

FlValue* LinuxProjection::SpatialStats(bool probe) {
  FlValue* map = Stats(probe);
  std::lock_guard<std::mutex> lock(mutex_);
  auto& counters = counters_;
  const auto& spatial = counters.spatial;
  const auto set = [map](const char* key, FlValue* value) {
    fl_value_set_string_take(map, key, value);
  };
  set("spatial", fl_value_new_bool(projection_ != nullptr &&
                                   projection_->spatial.has_value()));
  set("stereo", fl_value_new_bool(spatial.stereo));
  set("quality", fl_value_new_int(spatial.quality));
  set("renderFps", fl_value_new_float(spatial.render_fps));
  set("disparityFps", fl_value_new_float(spatial.disparity_fps));
  set("renderMs", fl_value_new_float(spatial.render_ms));
  set("disparityWidth", fl_value_new_int(spatial.disparity_width));
  set("disparityHeight", fl_value_new_int(spatial.disparity_height));
  set("eyeWidth", fl_value_new_int(spatial.eye_width));
  set("eyeHeight", fl_value_new_int(spatial.eye_height));
  set("viewpoint", fl_value_new_float(spatial.viewpoint));
  set("gpuTimer", fl_value_new_bool(spatial.gpu_timer));
  set("halfFloatMaps", fl_value_new_bool(spatial.half_float_maps));
  set("spatialDraws", fl_value_new_int(counters.spatial_draws));
  set("disparityRuns", fl_value_new_int(counters.disparity_runs));
  set("settleRuns", fl_value_new_int(counters.settle_runs));
  set("qualityChanges", fl_value_new_int(counters.quality_changes));
  set("drawnWidth", fl_value_new_int(counters.drawn_width));
  set("drawnHeight", fl_value_new_int(counters.drawn_height));
  set("showDisparity", fl_value_new_bool(spatial_debug_));
  set("requestedViewpoint", fl_value_new_float(viewpoint_));
  if (counters.probe_row_ready) {
    FlValue* pixels = fl_value_new_list();
    for (const auto pixel : counters.probe_row) {
      fl_value_append_take(pixels,
                           fl_value_new_int(static_cast<int64_t>(pixel)));
    }
    set("probeRow", pixels);
    counters.probe_row_ready = false;
    counters.probe_row.clear();
  }
  counters.spatial_draws = 0;
  counters.disparity_runs = 0;
  counters.settle_runs = 0;
  counters.quality_changes = 0;
  return map;
}

int64_t LinuxProjection::NextSettleNs() const {
  return spatial_renderer_ != nullptr ? spatial_renderer_->NextSettleNs() : 0;
}

void LinuxProjection::KnowTimeOfFrameKept(mpv_handle* handle) {
  if (frame_time_ >= 0.0 || !Stabilizing()) {
    return;
  }
  // The frame kept, drawn before the table came or the switch went on: a
  // paused video's is the one at time-pos
  double time_pos = -1.0;
  if (mpv_symbols()->get_property(handle, "time-pos", MPV_FORMAT_DOUBLE,
                                  &time_pos) >= 0) {
    frame_time_ = time_pos;
  }
}

double LinuxProjection::ReadFrameTime(mpv_render_context* render_context,
                                      mpv_handle* handle) {
  if (!Stabilizing()) {
    frame_clock_.Reset();
    return -1.0;
  }
  const MpvSymbols* mpv = mpv_symbols();
  double time_pos = -1.0;
  if (mpv->get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &time_pos) <
      0) {
    return -1.0;
  }
  if (frame_period_ <= 0.0 && frame_period_reads_ < 50) {
    frame_period_reads_++;
    double fps = 0.0;
    if (mpv->get_property(handle, "container-fps", MPV_FORMAT_DOUBLE, &fps) >=
            0 &&
        fps > 4.0 && fps < 250.0) {
      frame_period_ = 1.0 / fps;
    }
  }
  if (frame_period_ <= 0.0) {
    return time_pos;
  }
  mpv_render_frame_info info{0, 0};
  mpv_render_param param{MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info};
  if (mpv->render_context_get_info(render_context, param) < 0) {
    info.target_time = 0;
  }
  const int64_t now = mpv->get_time_us(handle);
  double speed = 1.0;
  if (mpv->get_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed) < 0) {
    speed = 1.0;
  }
  return frame_clock_.FrameTime(time_pos, info.target_time, now, speed,
                                frame_period_);
}

bool LinuxProjection::CorrectionAt(double frame_time, float out[9]) const {
  std::shared_ptr<const stabilization::Table> table;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!stabilization_enabled_) {
      return false;
    }
    table = stabilization_table_;
  }
  if (table == nullptr || frame_time < 0.0) {
    return false;
  }
  table->SampleMatrixAt(static_cast<int64_t>(std::llround(frame_time * 1e6)),
                        out);
  return true;
}

bool LinuxProjection::Draw(mpv_render_context* render_context,
                           mpv_handle* handle,
                           GLuint target_framebuffer,
                           int32_t width,
                           int32_t height) {
  const auto setup = Current();
  const MpvSymbols* mpv = mpv_symbols();
  if (setup == nullptr || renderer_ == nullptr || render_context == nullptr ||
      mpv == nullptr) {
    return false;
  }
  const auto start = std::chrono::steady_clock::now();
  // Whether mpv has a frame to show: a new one while playing, the current one
  // again after a seek or an option change. Without it only the view changed.
  const uint64_t flags = mpv->render_context_update(render_context);
  const bool mpv_frame = (flags & MPV_RENDER_UPDATE_FRAME) != 0;
  const bool frame_wanted = mpv_frame || !renderer_->has_frame();
  ProjectionView view;
  uint64_t generation = 0;
  bool probe = false;
  // Immuch360 (patch 21): the Spatial passes draw the output instead of the
  // view
  const bool spatial =
      setup->spatial.has_value() && spatial_renderer_ != nullptr;
  float viewpoint = 0.5f;
  bool show_disparity = false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    view = view_;
    generation = view_generation_;
    probe = counters_.probe_requested;
    viewpoint = viewpoint_;
    show_disparity = spatial_debug_;
  }
  const auto now_ns = SteadyNs();
  // A paused video settles its disparity a few more times (SpatialRenderer.kt):
  // the GLib timer TextureGL arms marks the texture for these draws
  const bool settle = spatial && spatial_renderer_->SettleDue(now_ns);
  if (!frame_wanted && generation == drawn_generation_ && !probe && !settle) {
    return false;
  }
  renderer_->set_target_framebuffer(target_framebuffer);
  if (spatial) {
    spatial_renderer_->set_target_framebuffer(target_framebuffer);
  }
  bool drew_frame = false;
  bool drew_flat = false;
  double size_ms = 0.0;
  double mpv_ms = 0.0;
  int flip_y = 0;
  int block_for_target_time = 0;
  if (frame_wanted) {
    const auto size_start = std::chrono::steady_clock::now();
    const auto [video_width, video_height] = VideoParamsSize(handle);
    size_ms = MillisecondsSince(size_start);
    // The time of the frame mpv is about to hand over, read before it is
    // drawn (patch 14)
    const double frame_time = ReadFrameTime(render_context, handle);
    const auto mpv_start = std::chrono::steady_clock::now();
    if (renderer_->EnsureFrame(video_width, video_height, *setup)) {
      mpv_opengl_fbo fbo{static_cast<int>(renderer_->frame_fbo()),
                         renderer_->frame_width(), renderer_->frame_height(),
                         kFrameFormat};
      mpv_render_param params[]{
          {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
          {MPV_RENDER_PARAM_FLIP_Y, &flip_y},
          {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      mpv->render_context_render(render_context, params);
      renderer_->set_has_frame(true);
      frame_time_ = frame_time;
      drew_frame = true;
    } else if (mpv_frame) {
      // mpv waits for each frame it hands over to be drawn: without an
      // intermediate texture the frame goes to the output as it is, so that
      // the playback goes on
      mpv_opengl_fbo fbo{static_cast<int>(target_framebuffer), width, height,
                         0};
      mpv_render_param params[]{
          {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
          {MPV_RENDER_PARAM_FLIP_Y, &flip_y},
          {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time},
          {MPV_RENDER_PARAM_INVALID, nullptr},
      };
      mpv->render_context_render(render_context, params);
      drew_flat = true;
    }
    mpv_ms = MillisecondsSince(mpv_start);
  }
  const auto view_start = std::chrono::steady_clock::now();
  if (!drew_frame) {
    KnowTimeOfFrameKept(handle);
  }
  float correction[9];
  const bool corrected = CorrectionAt(frame_time_, correction);
  bool drawn = false;
  if (!drew_flat && spatial) {
    // Immuch360 (patch 21): the frame of the intermediate texture through the
    // disparity and the synthesis; the stabilisation of patch 14 is for raw
    // 360 videos, not for the stereo pairs these passes take
    if (renderer_->has_frame()) {
      SpatialRenderer::Input input;
      input.frame_texture = renderer_->frame_texture();
      input.frame_width = renderer_->frame_width();
      input.frame_height = renderer_->frame_height();
      input.new_frame = drew_frame;
      input.viewpoint = viewpoint;
      input.view = view;
      input.show_disparity = show_disparity;
      input.width = width;
      input.height = height;
      input.now_ns = now_ns;
      drawn = spatial_renderer_->Draw(*setup->spatial, input);
    }
  } else if (!drew_flat) {
    drawn = renderer_->DrawView(*setup, view, width, height, 0,
                                corrected ? correction : nullptr);
  }
  const auto view_ms = MillisecondsSince(view_start);
  bool read = false;
  uint32_t pixels[5] = {0, 0, 0, 0, 0};
  std::vector<uint32_t> row;
  if (drawn && probe) {
    renderer_->ReadProbe(width, height, pixels);
    if (spatial) {
      spatial_renderer_->ReadRow(width, height, &row);
    }
    read = true;
  }
  SpatialCounters spatial_counters;
  if (spatial) {
    spatial_counters = spatial_renderer_->TakeCounters();
  }
  const auto total_ms = MillisecondsSince(start);
  drawn_generation_ = generation;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto& counters = counters_;
    if (spatial) {
      counters.spatial = spatial_counters;
      counters.spatial_draws += spatial_counters.draws;
      counters.disparity_runs += spatial_counters.disparity_runs;
      counters.settle_runs += spatial_counters.settle_runs;
      counters.quality_changes += spatial_counters.quality_changes;
      counters.drawn_width = width;
      counters.drawn_height = height;
      if (read) {
        counters.probe_row = std::move(row);
        counters.probe_row_ready = true;
      }
    }
    if (drawn) {
      counters.stabilized += corrected && !spatial ? 1 : 0;
      counters.frame_time = frame_time_;
      if (drew_frame) {
        counters.frames++;
        Keep(counters.frame_ms, total_ms);
        Keep(counters.size_ms, size_ms);
        Keep(counters.mpv_ms, mpv_ms);
        Keep(counters.view_ms, view_ms);
      } else {
        counters.redraws++;
        Keep(counters.redraw_ms, total_ms);
      }
    } else {
      counters.failed++;
    }
    counters.frame_width = renderer_->frame_width();
    counters.frame_height = renderer_->frame_height();
    counters.error = renderer_->error();
    if (spatial && !spatial_renderer_->error().empty()) {
      counters.error = spatial_renderer_->error();
    }
    if (read) {
      std::copy(pixels, pixels + 5, counters.probe);
      counters.probe_ready = true;
      counters.probe_requested = false;
    }
  }
  return drawn || drew_flat;
}

void LinuxProjection::Release() {
  if (renderer_ != nullptr) {
    renderer_->Release();
    renderer_.reset();
  }
  // Immuch360 (patch 21): the Spatial passes too
  if (spatial_renderer_ != nullptr) {
    spatial_renderer_->Release();
    spatial_renderer_.reset();
  }
  drawn_generation_ = 0;
  frame_time_ = -1.0;
  frame_clock_.Reset();
  frame_period_ = 0.0;
  frame_period_reads_ = 0;
}
