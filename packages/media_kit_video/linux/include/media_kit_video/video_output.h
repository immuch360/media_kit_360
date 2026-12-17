// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#ifndef VIDEO_OUTPUT_H_
#define VIDEO_OUTPUT_H_

#include <flutter_linux/flutter_linux.h>
#include <epoxy/egl.h>

#include "mpv/client.h"
#include "mpv/render.h"
#include "mpv/render_gl.h"

typedef struct _VideoOutputConfiguration {
  gint64 width;
  gint64 height;
  bool enable_hardware_acceleration;

  _VideoOutputConfiguration(gint64 width = NULL,
                            gint64 height = NULL,
                            bool enable_hardware_acceleration = true)
      : width(width),
        height(height),
        enable_hardware_acceleration(enable_hardware_acceleration) {}
} VideoOutputConfiguration;

// Callback invoked when the texture ID updates i.e. video dimensions changes.
typedef void (*TextureUpdateCallback)(gint64 id,
                                      gint64 width,
                                      gint64 height,
                                      gpointer context);

#define VIDEO_OUTPUT_TYPE (video_output_get_type())

G_DECLARE_FINAL_TYPE(VideoOutput,
                     video_output,
                     VIDEO_OUTPUT,
                     VIDEO_OUTPUT,
                     GObject)

#define VIDEO_OUTPUT(obj) \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), video_output_get_type(), VideoOutput))

/**
 * @brief Creates a new |VideoOutput| instance for given |handle|.
 *
 * @param texture_registrar |FlTextureRegistrar| reference.
 * @param handle |mpv_handle| reference casted to gint64.
 * @param width Preferred width of the video. Pass `NULL` for using texture
 * dimensions based on video's resolution.
 * @param height Preferred height of the video. Pass `NULL` for using texture
 * dimensions based on video's resolution.
 * @param enable_hardware_acceleration Whether to enable hardware acceleration.
 * @return VideoOutput*
 */
VideoOutput* video_output_new(FlTextureRegistrar* texture_registrar,
                              FlView* view,
                              gint64 handle,
                              VideoOutputConfiguration configuration);

/**
 * @brief Sets the callback invoked when the texture ID updates i.e. video
 * dimensions changes.
 *
 * @param self |VideoOutput| reference.
 * @param texture_update_callback Callback.
 * @param texture_update_callback_context Callback context.
 */
void video_output_set_texture_update_callback(
    VideoOutput* self,
    TextureUpdateCallback texture_update_callback,
    gpointer texture_update_callback_context);

/**
 * @brief Sets the required video output size. This forces |VideoOutput| to
 * resize the internal OpenGL surface / texture.
 *
 * @param texture_registrar |FlTextureRegistrar| reference.
 * @param width Preferred width of the video. Pass `NULL` for using texture
 * dimensions based on video's resolution.
 * @param height Preferred height of the video. Pass `NULL` for using texture
 * dimensions based on video's resolution.
 */
void video_output_set_size(VideoOutput* self, gint64 width, gint64 height);

mpv_render_context* video_output_get_render_context(VideoOutput* self);

GdkGLContext* video_output_get_gdk_gl_context(VideoOutput* self);

EGLDisplay video_output_get_egl_display(VideoOutput* self);

EGLContext video_output_get_egl_context(VideoOutput* self);

EGLSurface video_output_get_egl_surface(VideoOutput* self);

guint8* video_output_get_pixel_buffer(VideoOutput* self);

gint64 video_output_get_width(VideoOutput* self);

gint64 video_output_get_height(VideoOutput* self);

gint64 video_output_get_texture_id(VideoOutput* self);

void video_output_notify_texture_update(VideoOutput* self);

// Immuch360, renderer C on Linux (IMMUCH360-NOTE.md, patch 19)

class LinuxProjection;

mpv_handle* video_output_get_handle(VideoOutput* self);

// Held whenever the output's isolated context is current on a thread
GMutex* video_output_get_gl_mutex(VideoOutput* self);

// Null until the first projection or stabilisation call
LinuxProjection* video_output_get_projection(VideoOutput* self);

// The calls of lib/src/projection_output.dart, on the platform thread: each
// answers what Dart reads (a new reference) and marks the texture, so that
// Flutter's raster thread draws the change
FlValue* video_output_set_projection(VideoOutput* self, FlValue* arguments);
gboolean video_output_set_view(VideoOutput* self, FlValue* arguments);
FlValue* video_output_set_stabilization(VideoOutput* self, FlValue* arguments);
FlValue* video_output_projection_stats(VideoOutput* self, gboolean probe);

// Immuch360, the Spatial passes on Linux (IMMUCH360-NOTE.md, patch 21): the
// calls of lib/src/spatial_output.dart, on the platform thread, as above
FlValue* video_output_set_spatial(VideoOutput* self, FlValue* arguments);
gboolean video_output_set_viewpoint(VideoOutput* self, float viewpoint);
gboolean video_output_set_spatial_debug(VideoOutput* self,
                                        gboolean disparity_map);
FlValue* video_output_spatial_stats(VideoOutput* self, gboolean probe);

// Marks the texture again at |at_ns| (steady clock, nanoseconds) on the
// platform thread, so that the Spatial passes settle a paused picture; called
// by TextureGL's populate after a draw, with |gl_mutex| held
void video_output_arm_settle(VideoOutput* self, gint64 at_ns);

// Immuch360, the frame counter (IMMUCH360-NOTE.md, patch 25,
// common/renderer/frame_counter.h). Called where the texture is drawn (on
// Flutter's raster thread for TextureGL, on the platform thread for the S/W
// path): whether the frame mpv is about to hand over is a new video frame,
// read before the render call and only while the counter runs; that frame
// counted once it is in the texture, with mpv's A/V offset; a take of the
// texture by Flutter. VideoOutputManager.FrameCounts on the platform thread.
gboolean video_output_frame_is_new(VideoOutput* self);
void video_output_count_frame(VideoOutput* self, gboolean is_new);
void video_output_frame_taken(VideoOutput* self);
FlValue* video_output_frame_counts(VideoOutput* self);

#endif  // VIDEO_OUTPUT_H_