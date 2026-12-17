// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.

#include "include/media_kit_video/media_kit_video_plugin.h"

#ifndef MEDIA_KIT_LIBS_NOT_FOUND

#include <gtk/gtk.h>

#include "include/media_kit_video/utils.h"
#include "include/media_kit_video/video_output_manager.h"

#define MEDIA_KIT_VIDEO_PLUGIN(obj)                                     \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), media_kit_video_plugin_get_type(), \
                              MediaKitVideoPlugin))

struct _MediaKitVideoPlugin {
  GObject parent_instance;
  FlMethodChannel* channel;
  FlView* view;
  VideoOutputManager* video_output_manager;
};

G_DEFINE_TYPE(MediaKitVideoPlugin, media_kit_video_plugin, g_object_get_type())

// Immuch360 (patch 19): the handle of renderer C's calls, an int (a string in
// upstream's calls)
static gint64 media_kit_video_plugin_handle_of(FlValue* arguments) {
  if (arguments == NULL || fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    return 0;
  }
  FlValue* handle = fl_value_lookup_string(arguments, "handle");
  if (handle == NULL) {
    return 0;
  }
  if (fl_value_get_type(handle) == FL_VALUE_TYPE_INT) {
    return fl_value_get_int(handle);
  }
  if (fl_value_get_type(handle) == FL_VALUE_TYPE_STRING) {
    return g_ascii_strtoll(fl_value_get_string(handle), NULL, 10);
  }
  return 0;
}

static FlMethodResponse* media_kit_video_plugin_handle_projection(
    MediaKitVideoPlugin* self,
    const gchar* method,
    FlMethodCall* method_call) {
  FlValue* arguments = fl_method_call_get_args(method_call);
  VideoOutput* output = video_output_manager_get(
      self->video_output_manager, media_kit_video_plugin_handle_of(arguments));
  const auto refusal = [](const gchar* reason) {
    FlValue* result = fl_value_new_map();
    fl_value_set_string_take(result, "ok", fl_value_new_bool(false));
    fl_value_set_string_take(result, "reason", fl_value_new_string(reason));
    return result;
  };
  g_autoptr(FlValue) result = NULL;
  if (g_strcmp0(method, "VideoOutputManager.SetProjection") == 0) {
    result = output != NULL ? video_output_set_projection(output, arguments)
                            : refusal("no video output");
  } else if (g_strcmp0(method, "VideoOutputManager.SetView") == 0) {
    result = fl_value_new_bool(output != NULL &&
                               video_output_set_view(output, arguments));
  } else if (g_strcmp0(method, "VideoOutputManager.SetStabilization") == 0) {
    result = output != NULL ? video_output_set_stabilization(output, arguments)
                            : refusal("no video output");
  } else if (g_strcmp0(method, "VideoOutputManager.SetPartner") == 0) {
    // Two players for one raw file (patch 7) share their textures through
    // ANGLE on Windows; the Linux outputs' contexts share nothing
    result = refusal("two players for one raw file are drawn on Windows only");
  } else if (g_strcmp0(method, "VideoOutputManager.ProjectionStats") == 0 ||
             g_strcmp0(method, "VideoOutputManager.SpatialStats") == 0) {
    FlValue* probe = arguments != NULL &&
                             fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                         ? fl_value_lookup_string(arguments, "probe")
                         : NULL;
    const gboolean probe_value =
        probe != NULL && fl_value_get_type(probe) == FL_VALUE_TYPE_BOOL &&
        fl_value_get_bool(probe);
    const gboolean spatial =
        g_strcmp0(method, "VideoOutputManager.SpatialStats") == 0;
    result = output == NULL ? fl_value_new_null()
             : spatial      ? video_output_spatial_stats(output, probe_value)
                            : video_output_projection_stats(output, probe_value);
  } else if (g_strcmp0(method, "VideoOutputManager.SetSpatial") == 0) {
    // Immuch360, the Spatial passes on Linux (IMMUCH360-NOTE.md, patch 21):
    // answered as SetProjection, as on Windows
    result = output != NULL ? video_output_set_spatial(output, arguments)
                            : refusal("no video output");
  } else if (g_strcmp0(method, "VideoOutputManager.SetViewpoint") == 0) {
    FlValue* value = arguments != NULL &&
                             fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                         ? fl_value_lookup_string(arguments, "viewpoint")
                         : NULL;
    double viewpoint = 0.5;
    if (value != NULL && fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
      viewpoint = fl_value_get_float(value);
    } else if (value != NULL && fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
      viewpoint = static_cast<double>(fl_value_get_int(value));
    }
    result = fl_value_new_bool(
        output != NULL &&
        video_output_set_viewpoint(output, static_cast<float>(viewpoint)));
  } else if (g_strcmp0(method, "VideoOutputManager.FrameCounts") == 0) {
    // Immuch360, the frame counter (IMMUCH360-NOTE.md, patch 25)
    result = output != NULL ? video_output_frame_counts(output)
                            : fl_value_new_null();
  } else if (g_strcmp0(method, "VideoOutputManager.SetSpatialDebug") == 0) {
    FlValue* value = arguments != NULL &&
                             fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                         ? fl_value_lookup_string(arguments, "disparityMap")
                         : NULL;
    const gboolean disparity_map =
        value != NULL && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
        fl_value_get_bool(value);
    result = fl_value_new_bool(
        output != NULL && video_output_set_spatial_debug(output, disparity_map));
  } else {
    return FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

static void media_kit_video_plugin_handle_method_call(
    MediaKitVideoPlugin* self,
    FlMethodCall* method_call) {
  g_autoptr(FlMethodResponse) response = NULL;
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "VideoOutputManager.Create") == 0) {
    FlValue* arguments = fl_method_call_get_args(method_call);
    FlValue* handle = fl_value_lookup_string(arguments, "handle");
    FlValue* configuration = fl_value_lookup_string(arguments, "configuration");

    gint64 handle_value =
        g_ascii_strtoll(fl_value_get_string(handle), NULL, 10);
    VideoOutputConfiguration configuration_value = {};

    const gchar* configuration_width =
        fl_value_get_string(fl_value_lookup_string(configuration, "width"));
    const gchar* configuration_height =
        fl_value_get_string(fl_value_lookup_string(configuration, "height"));
    const bool configuration_enable_hardware_acceleration = fl_value_get_bool(
        fl_value_lookup_string(configuration, "enableHardwareAcceleration"));

    if (g_strcmp0(configuration_width, "null") != 0) {
      configuration_value.width =
          g_ascii_strtoll(configuration_width, NULL, 10);
    }
    if (g_strcmp0(configuration_height, "null") != 0) {
      configuration_value.height =
          g_ascii_strtoll(configuration_height, NULL, 10);
    }
    configuration_value.enable_hardware_acceleration =
        configuration_enable_hardware_acceleration;

    typedef struct _VideoOutputTextureUpdateCallbackData {
      FlMethodChannel* channel;
      gint64 handle;
    } VideoOutputTextureUpdateCallbackData;
    // TODO(@alexmercerind): Fix memory leak.
    VideoOutputTextureUpdateCallbackData* data =
        g_new0(VideoOutputTextureUpdateCallbackData, 1);
    data->channel = self->channel;
    data->handle = handle_value;
    video_output_manager_create(
        self->video_output_manager, handle_value, configuration_value,
        [](gint64 id, gint64 width, gint64 height, gpointer context) {
          auto data = (VideoOutputTextureUpdateCallbackData*)context;
          FlMethodChannel* channel = data->channel;
          gint64 handle = data->handle;
          FlValue* rect = fl_value_new_map();
          fl_value_set_string_take(rect, "left", fl_value_new_int(0));
          fl_value_set_string_take(rect, "top", fl_value_new_int(0));
          fl_value_set_string_take(rect, "width", fl_value_new_int(width));
          fl_value_set_string_take(rect, "height", fl_value_new_int(height));
          FlValue* result = fl_value_new_map();
          fl_value_set_string_take(result, "handle", fl_value_new_int(handle));
          fl_value_set_string_take(result, "id", fl_value_new_int(id));
          fl_value_set_string_take(result, "rect", rect);
          
          typedef struct {
            FlMethodChannel* channel;
            FlValue* result;
          } IdleCallbackData;
          
          IdleCallbackData* idle_data = g_new0(IdleCallbackData, 1);
          idle_data->channel = channel;
          idle_data->result = result;

          // `fl_method_channel_invoke_method` should be called from PlatformThread.
          g_idle_add([](gpointer user_data) -> gboolean {
            IdleCallbackData* idle_data = (IdleCallbackData*)user_data;
            fl_method_channel_invoke_method(idle_data->channel, "VideoOutput.Resize", 
                                          idle_data->result, NULL, NULL, NULL);
            g_free(idle_data);
            return G_SOURCE_REMOVE;
          }, idle_data);
        },
        data);
    FlValue* result = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "VideoOutputManager.SetSize") == 0) {
    FlValue* arguments = fl_method_call_get_args(method_call);
    FlValue* handle = fl_value_lookup_string(arguments, "handle");
    FlValue* width = fl_value_lookup_string(arguments, "width");
    FlValue* height = fl_value_lookup_string(arguments, "height");
    gint64 handle_value =
        g_ascii_strtoll(fl_value_get_string(handle), NULL, 10);
    gint64 width_value = 0;
    gint64 height_value = 0;
    if (g_strcmp0(fl_value_get_string(width), "null") != 0) {
      width_value = g_ascii_strtoll(fl_value_get_string(width), NULL, 10);
    }
    if (g_strcmp0(fl_value_get_string(height), "null") != 0) {
      height_value = g_ascii_strtoll(fl_value_get_string(height), NULL, 10);
    }
    video_output_manager_set_size(self->video_output_manager, handle_value,
                                  width_value, height_value);
    FlValue* result = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "VideoOutputManager.Dispose") == 0) {
    FlValue* arguments = fl_method_call_get_args(method_call);
    FlValue* handle = fl_value_lookup_string(arguments, "handle");
    gint64 handle_value =
        g_ascii_strtoll(fl_value_get_string(handle), NULL, 10);
    video_output_manager_dispose(self->video_output_manager, handle_value);
    FlValue* result = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));

  } else if (g_str_has_prefix(method, "VideoOutputManager.Set") ||
             g_strcmp0(method, "VideoOutputManager.ProjectionStats") == 0 ||
             g_strcmp0(method, "VideoOutputManager.SpatialStats") == 0 ||
             g_strcmp0(method, "VideoOutputManager.FrameCounts") == 0) {
    // Immuch360, renderer C on Linux (IMMUCH360-NOTE.md, patch 19): the calls
    // of lib/src/projection_output.dart, and since patch 21 those of the
    // Spatial passes (lib/src/spatial_output.dart); the headset view's are not
    // implemented here
    response = media_kit_video_plugin_handle_projection(self, method,
                                                        method_call);
  } else if (g_strcmp0(method, "Utils.EnterNativeFullscreen") == 0) {
    utils_enter_native_fullscreen(
        gtk_widget_get_toplevel(GTK_WIDGET(self->view)));
    FlValue* result = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "Utils.ExitNativeFullscreen") == 0) {
    utils_exit_native_fullscreen(
        gtk_widget_get_toplevel(GTK_WIDGET(self->view)));
    FlValue* result = fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(method_call, response, nullptr);
}

static void media_kit_video_plugin_dispose(GObject* object) {
  G_OBJECT_CLASS(media_kit_video_plugin_parent_class)->dispose(object);
}

static void media_kit_video_plugin_class_init(MediaKitVideoPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = media_kit_video_plugin_dispose;
}

static void media_kit_video_plugin_init(MediaKitVideoPlugin* self) {
  self->channel = NULL;
  self->video_output_manager = NULL;
}

static void method_call_cb(FlMethodChannel* channel,
                           FlMethodCall* method_call,
                           gpointer user_data) {
  MediaKitVideoPlugin* plugin = MEDIA_KIT_VIDEO_PLUGIN(user_data);
  media_kit_video_plugin_handle_method_call(plugin, method_call);
}

static MediaKitVideoPlugin* media_kit_video_plugin_new(
    FlPluginRegistrar* registrar) {
  MediaKitVideoPlugin* self = MEDIA_KIT_VIDEO_PLUGIN(
      g_object_new(media_kit_video_plugin_get_type(), nullptr));
  g_autoptr(FlMethodCodec) codec =
      FL_METHOD_CODEC(fl_standard_method_codec_new());
  self->channel =
      fl_method_channel_new(fl_plugin_registrar_get_messenger(registrar),
                            "com.alexmercerind/media_kit_video", codec);
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb, self,
                                            g_object_unref);
  FlTextureRegistrar* texture_registrar =
      fl_plugin_registrar_get_texture_registrar(registrar);
  FlView* view = fl_plugin_registrar_get_view(registrar);
  self->view = view;
  self->video_output_manager =
      video_output_manager_new(texture_registrar, view);
  return self;
}

void media_kit_video_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  media_kit_video_plugin_new(registrar);
}

#else

#include <iostream>

void media_kit_video_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  std::cout << "media_kit: WARNING: package:media_kit_libs_*** not found."
            << std::endl;
}

#endif
