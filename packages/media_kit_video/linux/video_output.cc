// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "include/media_kit_video/video_output.h"
#include "include/media_kit_video/isolated_egl.h"
#include "include/media_kit_video/mpv_symbols.h"
#include "include/media_kit_video/projection_output.h"
#include "include/media_kit_video/texture_gl.h"
#include "include/media_kit_video/texture_sw.h"

#include "frame_counter.h"

#include <epoxy/egl.h>
#include <epoxy/gl.h>
#include <epoxy/glx.h>

#include <chrono>
#include <gdk/gdkwayland.h>
#include <gdk/gdkx.h>

struct _VideoOutput {
  GObject parent_instance;
  TextureGL* texture_gl;
  EGLDisplay egl_display; /* EGL display for mpv rendering (shared with flutter). */
  EGLContext egl_context; /* Isolated EGL context (non-shared). */
  EGLSurface egl_surface; /* Place holder surface for activating egl context */
  guint8* pixel_buffer;
  TextureSW* texture_sw;
  GMutex mutex; /* Only used in S/W rendering. */
  mpv_handle* handle;
  mpv_render_context* render_context;
  gint64 width;
  gint64 height;
  VideoOutputConfiguration configuration;
  TextureUpdateCallback texture_update_callback;
  gpointer texture_update_callback_context;
  FlTextureRegistrar* texture_registrar;
  gboolean destroyed;
  // Immuch360, renderer C (patch 19): the OpenGL ES version of the isolated
  // context, the projection (null until the first SetProjection), and the
  // lock held whenever the isolated context is current on a thread for this
  // output (TextureGL's populate on the raster thread, the method calls on the
  // platform thread), so that it is never current on two threads at once
  EGLint client_version;
  LinuxProjection* projection;
  GMutex gl_mutex;
  // Immuch360, the Spatial passes (patch 21): the GLib timer that marks the
  // texture when they want to settle a paused picture, armed from the raster
  // thread, fired and removed on the platform thread. Behind |settle_mutex|;
  // |settle_closed| once the output is disposed.
  GMutex settle_mutex;
  guint settle_source;
  gboolean settle_closed;
  // Immuch360, the frame counter (patch 25): made with the output, freed when
  // the object is finalized, after the textures that feed it are gone
  frame_counter::FrameCounter* frame_counter;
};

G_DEFINE_TYPE(VideoOutput, video_output, G_TYPE_OBJECT)

static void video_output_dispose(GObject* object) {
  VideoOutput* self = VIDEO_OUTPUT(object);
  self->destroyed = TRUE;

  // Immuch360 (patch 21): no settling draw after this; the timer fires on this
  // thread, so it is not running now
  g_mutex_lock(&self->settle_mutex);
  self->settle_closed = TRUE;
  if (self->settle_source != 0) {
    g_source_remove(self->settle_source);
    self->settle_source = 0;
  }
  g_mutex_unlock(&self->settle_mutex);
  
  // Make sure that no more callbacks are invoked from mpv.
  if (self->render_context) {
    mpv_symbols()->render_context_set_update_callback(self->render_context, NULL, NULL);
  }

  // H/W
  if (self->texture_gl) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_gl));
    
    // Immuch360 (patch 10): mpv's render context is freed with the isolated
    // context current, whatever this thread had current (GDK's GL context on
    // the platform thread), which comes back after (isolated_egl.cc)
    g_mutex_lock(&self->gl_mutex);
    if (self->render_context != NULL) {
      IsolatedEglSaved saved;
      EGLint error = EGL_SUCCESS;
      const gboolean current =
          self->egl_context != EGL_NO_CONTEXT &&
          isolated_egl_enter(self->egl_display, self->egl_context, &saved,
                             &error);
      if (!current) {
        g_printerr(
            "media_kit: VideoOutput: mpv's render context freed without its "
            "EGL context. Error: 0x%x\n",
            error);
      }
      // Immuch360 (patch 19): renderer C's textures and programs too, which
      // go with the context otherwise
      if (self->projection != NULL && current) {
        self->projection->Release();
      }
      mpv_symbols()->render_context_free(self->render_context);
      self->render_context = NULL;
      if (self->egl_context != EGL_NO_CONTEXT) {
        isolated_egl_leave(self->egl_display, &saved);
      }
    }
    g_mutex_unlock(&self->gl_mutex);
    
    // Clean up EGL resources
    if (self->egl_context != EGL_NO_CONTEXT) {
      eglDestroyContext(self->egl_display, self->egl_context);
      self->egl_context = EGL_NO_CONTEXT;
    }
    
    g_object_unref(self->texture_gl);
  }
  // S/W
  if (self->texture_sw) {
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_sw));
    g_free(self->pixel_buffer);
    g_object_unref(self->texture_sw);
    if (self->render_context != NULL) {
      mpv_symbols()->render_context_free(self->render_context);
      self->render_context = NULL;
    }
  }
  
  delete self->projection;
  self->projection = NULL;
  g_mutex_clear(&self->mutex);
  g_mutex_clear(&self->gl_mutex);
  g_mutex_clear(&self->settle_mutex);
  G_OBJECT_CLASS(video_output_parent_class)->dispose(object);
}

static void video_output_finalize(GObject* object) {
  VideoOutput* self = VIDEO_OUTPUT(object);
  delete self->frame_counter;
  self->frame_counter = NULL;
  G_OBJECT_CLASS(video_output_parent_class)->finalize(object);
}

static void video_output_class_init(VideoOutputClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = video_output_dispose;
  // Immuch360, the frame counter (patch 25)
  G_OBJECT_CLASS(klass)->finalize = video_output_finalize;
}

static void video_output_init(VideoOutput* self) {
  self->texture_gl = NULL;
  self->egl_display = EGL_NO_DISPLAY;
  self->egl_context = EGL_NO_CONTEXT;
  self->egl_surface = EGL_NO_SURFACE;
  self->texture_sw = NULL;
  self->pixel_buffer = NULL;
  self->handle = NULL;
  self->render_context = NULL;
  self->width = 0;
  self->height = 0;
  self->configuration = VideoOutputConfiguration{};
  self->texture_update_callback = NULL;
  self->texture_update_callback_context = NULL;
  self->texture_registrar = NULL;
  self->destroyed = FALSE;
  g_mutex_init(&self->mutex);
  self->client_version = 0;
  self->projection = NULL;
  g_mutex_init(&self->gl_mutex);
  g_mutex_init(&self->settle_mutex);
  self->settle_source = 0;
  self->settle_closed = FALSE;
  self->frame_counter = new frame_counter::FrameCounter();
}

// Immuch360 (media_kit #1404): since Flutter 3.38 the engine's EGL context is
// current on the raster thread only, so eglGetCurrentDisplay() on the platform
// thread, where this plugin creates its outputs, returns EGL_NO_DISPLAY and the
// output fell back to S/W rendering, in which mpv runs no user shader and no
// hardware decoding reaches the screen. The isolated context below never
// shares with Flutter's: it only needs the EGLDisplay Flutter renders on, which
// is the one of GDK's native display (isolated_egl_display_from_gdk). That
// matters: the EGLImage made from mpv's texture is used in Flutter's context.
// Patch 10: GDK's own GL context, current on the platform thread once a frame
// is painted (GLX on X11, which made eglMakeCurrent fail there with
// EGL_BAD_ACCESS), is put aside while the isolated context is current, and is
// never taken for Flutter's (isolated_egl.cc).

// Immuch360 (patch 24): the hardware path of an output in the isolated
// context made current by isolated_egl_context_for: the EGLImage check, the
// texture Flutter shows, mpv's OpenGL render context. NULL when all went
// through; else the reason, with what the step made undone, so that the next
// OpenGL ES version (or mpv's software path) starts clean.
static const gchar* video_output_hardware_step(EGLDisplay display,
                                               EGLContext context,
                                               EGLint version,
                                               gpointer data) {
  VideoOutput* self = (VideoOutput*)data;
  // TextureGL's populate makes this context current for each frame
  self->egl_context = context;
  self->client_version = version;
  const gchar* renderer = (const gchar*)glGetString(GL_RENDERER);
  // Immuch360 (patch 10): TextureGL hands each frame to Flutter through an
  // EGLImage; without one the picture would stay black
  const gchar* problem = isolated_egl_texture_sharing_problem(display, context);
  if (problem != NULL) {
    self->egl_context = EGL_NO_CONTEXT;
    return problem;
  }
  // Create texture with our isolated context
  self->texture_gl = texture_gl_new(self);
  if (self->texture_gl == NULL ||
      !fl_texture_registrar_register_texture(self->texture_registrar,
                                             FL_TEXTURE(self->texture_gl))) {
    if (self->texture_gl != NULL) {
      g_printerr("media_kit: VideoOutput: Failed to register texture.\n");
    }
    g_clear_object(&self->texture_gl);
    self->egl_context = EGL_NO_CONTEXT;
    return "Flutter refused the texture";
  }
  // Initialize mpv with our isolated EGL context
  mpv_opengl_init_params gl_init_params{
      [](auto, auto name) { return (void*)eglGetProcAddress(name); },
      NULL,
  };
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_OPENGL},
      {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, (void*)&gl_init_params},
      {MPV_RENDER_PARAM_INVALID, (void*)0},
      {MPV_RENDER_PARAM_INVALID, (void*)0},
  };
  // VAAPI acceleration requires passing X11/Wayland display
  GdkDisplay* gdk_display = gdk_display_get_default();
  if (GDK_IS_WAYLAND_DISPLAY(gdk_display)) {
    params[2].type = MPV_RENDER_PARAM_WL_DISPLAY;
    params[2].data = gdk_wayland_display_get_wl_display(gdk_display);
  } else if (GDK_IS_X11_DISPLAY(gdk_display)) {
    params[2].type = MPV_RENDER_PARAM_X11_DISPLAY;
    params[2].data = gdk_x11_display_get_xdisplay(gdk_display);
  }
  const MpvSymbols* mpv = mpv_symbols();
  if (mpv->render_context_create(&self->render_context, self->handle,
                                 params) != 0) {
    g_printerr("media_kit: VideoOutput: Failed to create mpv_render_context.\n");
    self->render_context = NULL;
    fl_texture_registrar_unregister_texture(self->texture_registrar,
                                            FL_TEXTURE(self->texture_gl));
    g_clear_object(&self->texture_gl);
    self->egl_context = EGL_NO_CONTEXT;
    return "mpv refused the OpenGL render context";
  }
  mpv->render_context_set_update_callback(
      self->render_context,
      [](void* data) {
        VideoOutput* self = (VideoOutput*)data;
        if (self->destroyed) {
          return;
        }
        fl_texture_registrar_mark_texture_frame_available(
            self->texture_registrar, FL_TEXTURE(self->texture_gl));
      },
      self);
  // Immuch360 (patch 10): the path, the windowing system and the OpenGL
  // renderer (llvmpipe is Mesa's software renderer)
  g_print(
      "media_kit: VideoOutput: H/W rendering with isolated EGL context (%s, "
      "%s, OpenGL ES %d.0).\n",
      isolated_egl_windowing_system(),
      renderer != NULL ? renderer : "unknown renderer", version);
  return NULL;
}

VideoOutput* video_output_new(FlTextureRegistrar* texture_registrar,
                              FlView* view,
                              gint64 handle,
                              VideoOutputConfiguration configuration) {
  VideoOutput* self = VIDEO_OUTPUT(g_object_new(video_output_get_type(), NULL));
  self->texture_registrar = texture_registrar;
  self->handle = (mpv_handle*)handle;
  self->width = configuration.width;
  self->height = configuration.height;
  self->configuration = configuration;
#ifndef MPV_RENDER_API_TYPE_SW
  // MPV_RENDER_API_TYPE_SW must be available for S/W rendering.
  if (!self->configuration.enable_hardware_acceleration) {
    g_printerr("media_kit: VideoOutput: S/W rendering is not supported.\n");
  }
  self->configuration.enable_hardware_acceleration = TRUE;
#endif
  // Immuch360 (patch 8): without the functions of libmpv the output draws
  // nothing, on a S/W texture so that Dart still gets a texture id.
  const MpvSymbols* mpv = mpv_symbols();
  if (mpv == NULL) {
    g_printerr("media_kit: VideoOutput: libmpv is missing, nothing is drawn.\n");
    self->pixel_buffer = g_new0(guint8, SW_RENDERING_PIXEL_BUFFER_SIZE);
    self->texture_sw = texture_sw_new(self);
    fl_texture_registrar_register_texture(texture_registrar,
                                          FL_TEXTURE(self->texture_sw));
    return self;
  }
  mpv->set_option_string(self->handle, "video-sync", "audio");
  // Causes frame drops with `pulse` audio output. (SlotSun/dart_simple_live#42)
  // mpv_set_option_string(self->handle, "video-timing-offset", "0");
  gboolean hardware_acceleration_supported = FALSE;
  // Immuch360 (patch 10): why an output is drawn in S/W, said in the log
  const gchar* software_reason = "hardware acceleration is off";
  if (self->configuration.enable_hardware_acceleration) {
    // Immuch360 (patch 10): a context GDK made current is GDK's, not Flutter's
    gboolean gdk_current = gdk_gl_context_get_current() != NULL;
    // Get Flutter's current EGL display (DO NOT share context)
    EGLDisplay flutter_display = eglGetCurrentDisplay();
    EGLContext flutter_context = eglGetCurrentContext();
    // Immuch360 (#1404): Flutter's context is current here only before Flutter
    // 3.38 (and by chance after); otherwise take the display from GDK.
    gboolean flutter_current = !gdk_current &&
                               flutter_display != EGL_NO_DISPLAY &&
                               flutter_context != EGL_NO_CONTEXT;
    EGLDisplay egl_display =
        flutter_current ? flutter_display : isolated_egl_display_from_gdk();
    
    if (egl_display != EGL_NO_DISPLAY) {
      self->egl_display = egl_display;
      
      // Query Flutter's EGL config and reuse it for compatibility
      EGLConfig config = NULL;
      EGLint config_id = 0;
      
      if (!flutter_current) {
        config = isolated_egl_choose_config(self->egl_display);
      } else if (eglQueryContext(self->egl_display, flutter_context, EGL_CONFIG_ID, &config_id)) {
        g_print("media_kit: VideoOutput: Flutter's EGL config ID: %d\n", config_id);
        
        // Get Flutter's exact config
        EGLint num_configs = 0;
        EGLint config_attribs[] = { EGL_CONFIG_ID, config_id, EGL_NONE };
        
        if (eglChooseConfig(self->egl_display, config_attribs, &config, 1, &num_configs) && num_configs > 0) {
          g_print("media_kit: VideoOutput: Using Flutter's EGL config.\n");
        } else {
          g_printerr("media_kit: VideoOutput: Failed to get Flutter's EGL config by ID.\n");
          config = NULL;
        }
      } else {
        g_printerr("media_kit: VideoOutput: Failed to query Flutter's EGL config ID.\n");
      }
      
      software_reason = "no EGL config";
      if (config != NULL) {
        // Create an isolated EGL context (NOT shared with Flutter)
        // This prevents OpenGL state pollution and resource contention
        // Immuch360 (patch 19): OpenGL ES 3.0 first, which renderer C needs,
        // as patch 1 asks on Windows. Patch 24: the whole hardware path tried
        // again in ES 2.0 when any step of it fails in 3.0, as build 37 drew
        // every video in ES 2.0 (isolated_egl_context_for)
        EGLint version = 0;
        const gchar* reason = NULL;
        EGLContext context = isolated_egl_context_for(
            self->egl_display, config, video_output_hardware_step, self,
            &version, &reason);
        if (context != EGL_NO_CONTEXT) {
          self->egl_context = context;
          self->client_version = version;
          hardware_acceleration_supported = TRUE;
        } else {
          self->egl_context = EGL_NO_CONTEXT;
          self->client_version = 0;
          software_reason = reason;
        }
      } else {
        g_printerr("media_kit: VideoOutput: Could not obtain Flutter's EGL config.\n");
      }
    } else {
      g_printerr("media_kit: VideoOutput: EGL display or context is invalid.\n");
      software_reason = "no EGL display";
    }
  }
#ifdef MPV_RENDER_API_TYPE_SW
  if (!hardware_acceleration_supported) {
    // Immuch360 (patch 10): with the reason
    g_printerr("media_kit: VideoOutput: S/W rendering (%s).\n",
               software_reason);
    // H/W rendering failed. Fallback to S/W rendering.
    self->pixel_buffer = g_new0(guint8, SW_RENDERING_PIXEL_BUFFER_SIZE);
    self->texture_gl = NULL;
    self->texture_sw = texture_sw_new(self);
    if (fl_texture_registrar_register_texture(texture_registrar,
                                              FL_TEXTURE(self->texture_sw))) {
      mpv_render_param params[] = {
          {MPV_RENDER_PARAM_API_TYPE, (void*)MPV_RENDER_API_TYPE_SW},
          {MPV_RENDER_PARAM_INVALID, (void*)0},
      };
      if (mpv->render_context_create(&self->render_context, self->handle,
                                     params) == 0) {
        mpv->render_context_set_update_callback(
            self->render_context,
            [](void* data) {
              gdk_threads_add_idle(
                  [](gpointer data) -> gboolean {
                    VideoOutput* self = (VideoOutput*)data;
                    if (self->destroyed) {
                      return FALSE;
                    }
                    g_mutex_lock(&self->mutex);
                    gint64 width = video_output_get_width(self);
                    gint64 height = video_output_get_height(self);
                    if (width > 0 && height > 0) {
                      // Immuch360, the frame counter (patch 25)
                      const gboolean is_new =
                          video_output_frame_is_new(self);
                      gint32 size[]{(gint32)width, (gint32)height};
                      gint32 pitch = 4 * (gint32)width;
                      mpv_render_param params[]{
                          {MPV_RENDER_PARAM_SW_SIZE, size},
                          {MPV_RENDER_PARAM_SW_FORMAT, (void*)"rgb0"},
                          {MPV_RENDER_PARAM_SW_STRIDE, &pitch},
                          {MPV_RENDER_PARAM_SW_POINTER, self->pixel_buffer},
                          {MPV_RENDER_PARAM_INVALID, (void*)0},
                      };
                      mpv_symbols()->render_context_render(self->render_context, params);
                      video_output_count_frame(self, is_new);
                      fl_texture_registrar_mark_texture_frame_available(
                          self->texture_registrar,
                          FL_TEXTURE(self->texture_sw));
                    }
                    g_mutex_unlock(&self->mutex);
                    return FALSE;
                  },
                  data);
            },
            self);
      }
    }
  }
#endif
  return self;
}

void video_output_set_texture_update_callback(
    VideoOutput* self,
    TextureUpdateCallback texture_update_callback,
    gpointer texture_update_callback_context) {
  self->texture_update_callback = texture_update_callback;
  self->texture_update_callback_context = texture_update_callback_context;
  // Notify initial dimensions as (1, 1) if |width| & |height| are 0 i.e.
  // texture & video frame size is based on playing file's resolution. This
  // will make sure that `Texture` widget on Flutter's widget tree is actually
  // mounted & |fl_texture_registrar_mark_texture_frame_available| actually
  // invokes the |TextureGL| or |TextureSW| callbacks. Otherwise it will be a
  // never ending deadlock where no video frames are ever rendered.
  gint64 texture_id = video_output_get_texture_id(self);
  if (self->width == 0 || self->height == 0) {
    self->texture_update_callback(texture_id, 1, 1,
                                  self->texture_update_callback_context);
  } else {
    self->texture_update_callback(texture_id, self->width, self->height,
                                  self->texture_update_callback_context);
  }
}

void video_output_set_size(VideoOutput* self, gint64 width, gint64 height) {
  // Ideally, a mutex should be used here & |video_output_get_width| +
  // |video_output_get_height|. However, that is throwing everything into a
  // deadlock. Flutter itself seems to have some synchronization mechanism in
  // rendering & platform channels AFAIK.

  // H/W
  if (self->texture_gl) {
    self->width = width;
    self->height = height;
  }
  // S/W
  if (self->texture_sw) {
    self->width = CLAMP(width, 0, SW_RENDERING_MAX_WIDTH);
    self->height = CLAMP(height, 0, SW_RENDERING_MAX_HEIGHT);
  }
}

mpv_render_context* video_output_get_render_context(VideoOutput* self) {
  return self->render_context;
}

EGLDisplay video_output_get_egl_display(VideoOutput* self) {
  return self->egl_display;
}

EGLContext video_output_get_egl_context(VideoOutput* self) {
  return self->egl_context;
}

EGLSurface video_output_get_egl_surface(VideoOutput* self) {
  return self->egl_surface;
}

guint8* video_output_get_pixel_buffer(VideoOutput* self) {
  return self->pixel_buffer;
}

gint64 video_output_get_width(VideoOutput* self) {
  // Immuch360 (patch 19): renderer C's output size while it draws the view
  int32_t projection_width = 0, projection_height = 0;
  if (self->texture_gl != NULL && self->projection != NULL &&
      self->projection->OutputSize(&projection_width, &projection_height)) {
    return projection_width;
  }

  // Fixed width.
  if (self->width) {
    return self->width;
  }

  // Video resolution dependent width.
  gint64 width = 0;
  gint64 height = 0;

  // Immuch360 (patch 8): no libmpv, no size; and a node mpv did not fill
  // reads as no map
  const MpvSymbols* mpv = mpv_symbols();
  if (mpv == NULL) {
    return 0;
  }
  mpv_node params{};
  mpv->get_property(self->handle, "video-out-params", MPV_FORMAT_NODE, &params);

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv->free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (self->texture_sw != NULL) {
    // Make sure |width| & |height| fit between |SW_RENDERING_MAX_WIDTH| &
    // |SW_RENDERING_MAX_HEIGHT| while maintaining aspect ratio.
    if (width >= SW_RENDERING_MAX_WIDTH) {
      return SW_RENDERING_MAX_WIDTH;
    }
    if (height >= SW_RENDERING_MAX_HEIGHT) {
      return width / height * SW_RENDERING_MAX_HEIGHT;
    }
  }

  return width;
}

gint64 video_output_get_height(VideoOutput* self) {
  // Immuch360 (patch 19): renderer C's output size while it draws the view
  int32_t projection_width = 0, projection_height = 0;
  if (self->texture_gl != NULL && self->projection != NULL &&
      self->projection->OutputSize(&projection_width, &projection_height)) {
    return projection_height;
  }

  // Fixed height.
  if (self->width) {
    return self->height;
  }

  // Video resolution dependent height.
  gint64 width = 0;
  gint64 height = 0;

  // Immuch360 (patch 8): no libmpv, no size; and a node mpv did not fill
  // reads as no map
  const MpvSymbols* mpv = mpv_symbols();
  if (mpv == NULL) {
    return 0;
  }
  mpv_node params{};
  mpv->get_property(self->handle, "video-out-params", MPV_FORMAT_NODE, &params);

  int64_t dw = 0, dh = 0, rotate = 0;
  if (params.format == MPV_FORMAT_NODE_MAP) {
    for (int32_t i = 0; i < params.u.list->num; i++) {
      char* key = params.u.list->keys[i];
      auto value = params.u.list->values[i];
      if (value.format == MPV_FORMAT_INT64) {
        if (strcmp(key, "dw") == 0) {
          dw = value.u.int64;
        }
        if (strcmp(key, "dh") == 0) {
          dh = value.u.int64;
        }
        if (strcmp(key, "rotate") == 0) {
          rotate = value.u.int64;
        }
      }
    }
    mpv->free_node_contents(&params);
  }

  width = rotate == 0 || rotate == 180 ? dw : dh;
  height = rotate == 0 || rotate == 180 ? dh : dw;

  if (self->texture_sw != NULL) {
    // Make sure |width| & |height| fit between |SW_RENDERING_MAX_WIDTH| &
    // |SW_RENDERING_MAX_HEIGHT| while maintaining aspect ratio.
    if (height >= SW_RENDERING_MAX_HEIGHT) {
      return SW_RENDERING_MAX_HEIGHT;
    }
    if (width >= SW_RENDERING_MAX_WIDTH) {
      return height / width * SW_RENDERING_MAX_WIDTH;
    }
  }

  return height;
}

gint64 video_output_get_texture_id(VideoOutput* self) {
  // H/W
  if (self->texture_gl) {
    return (gint64)self->texture_gl;
  }
  // S/W
  if (self->texture_sw) {
    return (gint64)self->texture_sw;
  }
  g_assert_not_reached();
  return -1;
}

void video_output_notify_texture_update(VideoOutput* self) {
  gint64 id = video_output_get_texture_id(self);
  gint64 width = video_output_get_width(self);
  gint64 height = video_output_get_height(self);
  gpointer context = self->texture_update_callback_context;
  if (self->texture_update_callback != NULL) {
    self->texture_update_callback(id, width, height, context);
  }
}

// Immuch360, renderer C on Linux (IMMUCH360-NOTE.md, patch 19)

mpv_handle* video_output_get_handle(VideoOutput* self) {
  return self->handle;
}

GMutex* video_output_get_gl_mutex(VideoOutput* self) {
  return &self->gl_mutex;
}

LinuxProjection* video_output_get_projection(VideoOutput* self) {
  return self->projection;
}

static void video_output_request_draw(VideoOutput* self) {
  if (self->texture_gl != NULL && !self->destroyed) {
    fl_texture_registrar_mark_texture_frame_available(
        self->texture_registrar, FL_TEXTURE(self->texture_gl));
  }
}

static FlValue* video_output_refusal(const gchar* reason) {
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "ok", fl_value_new_bool(false));
  fl_value_set_string_take(result, "reason", fl_value_new_string(reason));
  return result;
}

// SetProjection and SetSpatial (patch 21): renderer C on or off with |setup|,
// configured with the isolated context current, then the texture marked
static FlValue* video_output_configure(VideoOutput* self,
                                       std::optional<ProjectionSetup> setup,
                                       const float* viewpoint) {
  if (self->texture_gl == NULL || self->render_context == NULL ||
      self->egl_context == EGL_NO_CONTEXT) {
    // mpv's software render API: no OpenGL context to draw the view in
    if (!setup.has_value()) {
      FlValue* result = fl_value_new_map();
      fl_value_set_string_take(result, "ok", fl_value_new_bool(true));
      return result;
    }
    return video_output_refusal("software rendering");
  }
  if (self->projection == NULL) {
    if (!setup.has_value()) {
      FlValue* result = fl_value_new_map();
      fl_value_set_string_take(result, "ok", fl_value_new_bool(true));
      return result;
    }
    self->projection = new LinuxProjection(self->handle);
  }
  if (viewpoint != NULL) {
    self->projection->SetViewpoint(*viewpoint);
  }
  FlValue* result = NULL;
  g_mutex_lock(&self->gl_mutex);
  IsolatedEglSaved saved;
  EGLint error = EGL_SUCCESS;
  if (isolated_egl_enter(self->egl_display, self->egl_context, &saved,
                         &error)) {
    result =
        self->projection->Configure(std::move(setup), self->client_version);
  } else {
    gchar* reason = g_strdup_printf(
        "the isolated EGL context could not be made current (0x%x)", error);
    result = video_output_refusal(reason);
    g_free(reason);
  }
  isolated_egl_leave(self->egl_display, &saved);
  g_mutex_unlock(&self->gl_mutex);
  // The texture at its new size (the output's, or the video's again), drawn
  // at once, a paused video too
  video_output_request_draw(self);
  return result;
}

FlValue* video_output_set_projection(VideoOutput* self, FlValue* arguments) {
  return video_output_configure(self, LinuxProjection::SetupOf(arguments),
                                NULL);
}

// Immuch360, the Spatial passes on Linux (IMMUCH360-NOTE.md, patch 21): the
// calls of lib/src/spatial_output.dart, answered as on Windows

FlValue* video_output_set_spatial(VideoOutput* self, FlValue* arguments) {
  std::optional<ProjectionSetup> setup =
      LinuxProjection::SpatialSetupOf(arguments);
  // Patch 24 (the T1 audit): the arguments read as a map only once they are
  // one, as the other handlers do (the plugin finds no output for anything
  // else, so this is a guard, not a path a call takes)
  FlValue* given = arguments != NULL &&
                           fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                       ? fl_value_lookup_string(arguments, "viewpoint")
                       : NULL;
  float viewpoint = 0.5f;
  const bool has_viewpoint =
      setup.has_value() && given != NULL &&
      (fl_value_get_type(given) == FL_VALUE_TYPE_FLOAT ||
       fl_value_get_type(given) == FL_VALUE_TYPE_INT);
  if (has_viewpoint) {
    viewpoint = fl_value_get_type(given) == FL_VALUE_TYPE_FLOAT
                    ? static_cast<float>(fl_value_get_float(given))
                    : static_cast<float>(fl_value_get_int(given));
  }
  return video_output_configure(self, std::move(setup),
                                has_viewpoint ? &viewpoint : NULL);
}

gboolean video_output_set_viewpoint(VideoOutput* self, float viewpoint) {
  if (self->texture_gl == NULL) {
    return self->texture_sw != NULL;
  }
  if (self->projection == NULL) {
    self->projection = new LinuxProjection(self->handle);
  }
  if (self->projection->SetViewpoint(viewpoint)) {
    video_output_request_draw(self);
  }
  return TRUE;
}

gboolean video_output_set_spatial_debug(VideoOutput* self,
                                        gboolean disparity_map) {
  if (self->texture_gl == NULL) {
    return self->texture_sw != NULL;
  }
  if (self->projection == NULL) {
    self->projection = new LinuxProjection(self->handle);
  }
  if (self->projection->SetSpatialDebug(disparity_map)) {
    video_output_request_draw(self);
  }
  return TRUE;
}

FlValue* video_output_spatial_stats(VideoOutput* self, gboolean probe) {
  if (self->projection == NULL) {
    FlValue* map = fl_value_new_map();
    fl_value_set_string_take(map, "enabled", fl_value_new_bool(false));
    fl_value_set_string_take(map, "spatial", fl_value_new_bool(false));
    return map;
  }
  FlValue* map = self->projection->SpatialStats(probe);
  if (probe) {
    video_output_request_draw(self);
  }
  return map;
}

static gboolean video_output_settle_fired(gpointer data) {
  VideoOutput* self = (VideoOutput*)data;
  g_mutex_lock(&self->settle_mutex);
  self->settle_source = 0;
  const gboolean closed = self->settle_closed;
  g_mutex_unlock(&self->settle_mutex);
  if (!closed) {
    video_output_request_draw(self);
  }
  return G_SOURCE_REMOVE;
}

void video_output_arm_settle(VideoOutput* self, gint64 at_ns) {
  if (at_ns <= 0) {
    return;
  }
  g_mutex_lock(&self->settle_mutex);
  // One timer at a time: the passes ask for a later time after each draw, so a
  // timer already armed fires first, its draw arms the next one
  if (!self->settle_closed && self->settle_source == 0) {
    const gint64 now_ns =
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch())
            .count();
    const gint64 delay_ms =
        CLAMP((at_ns - now_ns + 999999) / 1000000, 1, 1000);
    self->settle_source = g_timeout_add(static_cast<guint>(delay_ms),
                                        video_output_settle_fired, self);
  }
  g_mutex_unlock(&self->settle_mutex);
}

gboolean video_output_set_view(VideoOutput* self, FlValue* arguments) {
  if (self->projection == NULL) {
    return self->texture_gl != NULL || self->texture_sw != NULL;
  }
  self->projection->SetView(LinuxProjection::ViewOf(arguments));
  video_output_request_draw(self);
  return TRUE;
}

FlValue* video_output_set_stabilization(VideoOutput* self, FlValue* arguments) {
  FlValue* table_flag = fl_value_lookup_string(arguments, "table");
  const bool replace = table_flag != NULL &&
                       fl_value_get_type(table_flag) == FL_VALUE_TYPE_BOOL &&
                       fl_value_get_bool(table_flag);
  FlValue* enabled_value = fl_value_lookup_string(arguments, "enabled");
  const bool enabled = enabled_value != NULL &&
                       fl_value_get_type(enabled_value) == FL_VALUE_TYPE_BOOL &&
                       fl_value_get_bool(enabled_value);
  std::optional<std::shared_ptr<const stabilization::Table>> table;
  if (replace) {
    std::string reason;
    auto made = LinuxProjection::TableOf(arguments, &reason);
    if (made == nullptr && !reason.empty()) {
      return video_output_refusal(reason.c_str());
    }
    table = made;
  }
  if (self->texture_gl == NULL) {
    return video_output_refusal("software rendering");
  }
  if (self->projection == NULL) {
    self->projection = new LinuxProjection(self->handle);
  }
  self->projection->SetStabilization(enabled, table);
  video_output_request_draw(self);
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "ok", fl_value_new_bool(true));
  return result;
}

// Immuch360 (patch 24): how mpv hands this output its frames, in the words of
// the macOS plugin (patch 20): "TextureGL" for mpv's OpenGL renderer in the
// isolated context, "TextureSW" for its software render API (no usable EGL
// context, or hardware acceleration off), which draws at most
// SW_RENDERING_MAX_WIDTH x SW_RENDERING_MAX_HEIGHT and runs none of mpv's
// scalers: the app's sharper picture can do nothing there and says so
static void video_output_add_frame_source(VideoOutput* self, FlValue* map) {
  fl_value_set_string_take(
      map, "frameSource",
      fl_value_new_string(self->texture_gl != NULL ? "TextureGL"
                                                   : "TextureSW"));
}

FlValue* video_output_projection_stats(VideoOutput* self, gboolean probe) {
  if (self->projection == NULL) {
    FlValue* map = fl_value_new_map();
    fl_value_set_string_take(map, "enabled", fl_value_new_bool(false));
    video_output_add_frame_source(self, map);
    return map;
  }
  FlValue* map = self->projection->Stats(probe);
  video_output_add_frame_source(self, map);
  if (probe) {
    video_output_request_draw(self);
  }
  return map;
}

// Immuch360, the frame counter (IMMUCH360-NOTE.md, patch 25)

static_assert(
    frame_counter::kInfoPresent ==
            static_cast<uint64_t>(MPV_RENDER_FRAME_INFO_PRESENT) &&
        frame_counter::kInfoRedraw ==
            static_cast<uint64_t>(MPV_RENDER_FRAME_INFO_REDRAW) &&
        frame_counter::kInfoRepeat ==
            static_cast<uint64_t>(MPV_RENDER_FRAME_INFO_REPEAT),
    "the flags of mpv's next frame, as frame_counter.h copies them");

gboolean video_output_frame_is_new(VideoOutput* self) {
  // Only while Dart reads the counter: a player nobody measures draws as
  // before
  if (self->frame_counter == NULL || !self->frame_counter->armed() ||
      self->render_context == NULL) {
    return FALSE;
  }
  mpv_render_frame_info info{0, 0};
  mpv_render_param param{MPV_RENDER_PARAM_NEXT_FRAME_INFO, &info};
  return mpv_symbols()->render_context_get_info(self->render_context,
                                                param) >= 0 &&
         frame_counter::IsNewFrame(info.flags);
}

void video_output_count_frame(VideoOutput* self, gboolean is_new) {
  if (!is_new || self->frame_counter == NULL) {
    return;
  }
  self->frame_counter->NewFrame();
  // mpv's A/V offset of the frame shown (its avsync property), in seconds
  double offset = 0.0;
  if (mpv_symbols()->get_property(self->handle, "avsync", MPV_FORMAT_DOUBLE,
                                  &offset) >= 0) {
    self->frame_counter->AvOffset(offset);
  }
}

void video_output_frame_taken(VideoOutput* self) {
  if (self->frame_counter != NULL) {
    self->frame_counter->Taken();
  }
}

FlValue* video_output_frame_counts(VideoOutput* self) {
  if (self->frame_counter == NULL) {
    return fl_value_new_null();
  }
  const auto counts = self->frame_counter->Read(
      std::chrono::duration_cast<std::chrono::nanoseconds>(
          std::chrono::steady_clock::now().time_since_epoch())
          .count());
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "armed", fl_value_new_bool(counts.armed));
  fl_value_set_string_take(
      map, "spanMs",
      fl_value_new_float(static_cast<double>(counts.span_ns) / 1e6));
  fl_value_set_string_take(map, "takes", fl_value_new_int(counts.takes));
  fl_value_set_string_take(map, "shown", fl_value_new_int(counts.shown));
  fl_value_set_string_take(map, "repeated", fl_value_new_int(counts.repeated));
  fl_value_set_string_take(map, "newFrames",
                           fl_value_new_int(counts.new_frames));
  fl_value_set_string_take(map, "dropped", fl_value_new_int(counts.dropped));
  fl_value_set_string_take(map, "pending", fl_value_new_int(counts.pending));
  fl_value_set_string_take(map, "mostPerTake",
                           fl_value_new_int(counts.most_per_take));
  fl_value_set_string_take(map, "avSamples",
                           fl_value_new_int(counts.av_samples));
  fl_value_set_string_take(map, "avLastMs",
                           fl_value_new_float(counts.av_last_ms));
  fl_value_set_string_take(map, "avMeanMs",
                           fl_value_new_float(counts.av_mean_ms));
  fl_value_set_string_take(map, "avLargestMs",
                           fl_value_new_float(counts.av_largest_ms));
  // mpv's counts since the file opened, when it gives them
  const MpvSymbols* mpv = mpv_symbols();
  if (mpv != NULL && self->handle != NULL) {
    const char* properties[][2] = {
        {"frame-drop-count", "frameDropCount"},
        {"decoder-frame-drop-count", "decoderFrameDropCount"},
        {"vo-delayed-frame-count", "voDelayedFrameCount"},
        {"mistimed-frame-count", "mistimedFrameCount"},
    };
    for (const auto& property : properties) {
      int64_t count = 0;
      if (mpv->get_property(self->handle, property[0], MPV_FORMAT_INT64,
                            &count) >= 0) {
        fl_value_set_string_take(map, property[1], fl_value_new_int(count));
      }
    }
  }
  return map;
}
