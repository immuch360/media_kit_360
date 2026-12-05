// Immuch360: the check of the Spatial 2.5D passes as the Linux plugin builds
// them (IMMUCH360-NOTE.md, patch 21), on Mesa without a window: the shared
// common/renderer/spatial_renderer.cc compiled with PROJECTION_RENDERER_EPOXY
// (its OpenGL calls through libepoxy), in an OpenGL ES 3.0 context without a
// surface, as the plugin's isolated context is. The passes draw into the FBO
// of a texture, as TextureGL's, never into the default framebuffer, which such
// a context does not have:
// - every program compiles and links; an ES 2.0 context is refused;
// - a side by side stereo frame (each eye 640 x 360: green dots at disparity
//   0, a square of red dots 24 pixels nearer, its left edge at x 332 in the
//   left eye and 308 in the right one): at p = 0 the view is the left eye, at
//   p = 1 the right eye (the square's edge on the middle row, and the pixels of
//   the square's band against each eye), half way the square moved by 12
//   pixels; the disparity map shows the square nearer; the middle row the
//   probe reads is the target's;
// - the settling runs of a paused picture end;
// - a top and bottom 3D 360 frame: at p = 0 the view is renderer C's view of
//   the top eye, at p = 1 of the bottom eye, at the same view and size;
// - a VR180 eye: the picture ahead, black behind;
// - the default framebuffer is bound again after each draw.
//
// Built and run by the Linux job of .github/workflows/ci.yml, from linux/:
//   g++ -std=c++17 -Wall -Wextra -Werror -DPROJECTION_RENDERER_EPOXY
//     -I../common/renderer test/spatial_renderer_test.cc
//     ../common/renderer/spatial_renderer.cc
//     ../common/renderer/projection_renderer.cc
//     $(pkg-config --cflags --libs epoxy)
//   LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless ./a.out

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>

#include "projection_renderer.h"
#include "projection_view.h"
#include "spatial_renderer.h"

namespace {

int failures = 0;

void Check(bool condition, const std::string& what) {
  std::printf("%s %s\n", condition ? "ok  " : "FAIL", what.c_str());
  if (!condition) {
    failures++;
  }
}

constexpr int64_t kSecond = 1000000000LL;

// The flat stereo pair, as the app's integration test makes it
constexpr int kEyeWidth = 640;
constexpr int kEyeHeight = 360;
constexpr int kDisparity = 24;
constexpr int kSquareX = 332;
constexpr int kSquareWidth = 160;
constexpr int kSquareY = 90;
constexpr int kSquareHeight = 180;

// The 360 pair: each eye an equirectangular 1024 x 512, one above the other
constexpr int kSphereWidth = 1024;
constexpr int kSphereEyeHeight = 512;
constexpr int kSphereDisparity = 16;
constexpr int kSphereSquareX = 472;
constexpr int kSphereSquareWidth = 80;
constexpr int kSphereSquareY = 216;
constexpr int kSphereSquareHeight = 80;

using Rgba = std::vector<unsigned char>;

// Random dots of 4 x 4 pixels, green for the background, red for the square
// whose left edge is at |square_x| in this eye
void PaintEye(Rgba* frame, int frame_width, int x0, int y0, int width,
              int height, int square_x, int square_y, int square_width,
              int square_height, const std::vector<bool>& background,
              const std::vector<bool>& square) {
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      unsigned char* p = &(*frame)[((y0 + y) * frame_width + x0 + x) * 4];
      const bool in_square = x >= square_x && x < square_x + square_width &&
                             y >= square_y && y < square_y + square_height;
      if (in_square) {
        const bool bit =
            square[((y - square_y) / 4) * (square_width / 4) +
                   (x - square_x) / 4];
        p[0] = bit ? 220 : 70;
        p[1] = 20;
      } else {
        const bool bit = background[(y / 4) * (width / 4) + x / 4];
        p[0] = 20;
        p[1] = bit ? 200 : 50;
      }
      p[2] = 20;
      p[3] = 255;
    }
  }
}

std::vector<bool> Dots(std::mt19937* random, int count) {
  std::vector<bool> dots(count);
  for (int i = 0; i < count; i++) {
    dots[i] = ((*random)() & 1) != 0;
  }
  return dots;
}

GLuint Upload(const Rgba& pixels, int width, int height) {
  GLuint texture = 0;
  glGenTextures(1, &texture);
  glBindTexture(GL_TEXTURE_2D, texture);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA,
               GL_UNSIGNED_BYTE, pixels.data());
  glBindTexture(GL_TEXTURE_2D, 0);
  return texture;
}

// The texture Flutter shows and its FBO, as TextureGL makes them
struct Target {
  GLuint texture = 0;
  GLuint framebuffer = 0;
  int width = 0;
  int height = 0;
};

Target MakeTarget(int width, int height) {
  Target target;
  target.width = width;
  target.height = height;
  glGenTextures(1, &target.texture);
  glBindTexture(GL_TEXTURE_2D, target.texture);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA,
               GL_UNSIGNED_BYTE, nullptr);
  glBindTexture(GL_TEXTURE_2D, 0);
  glGenFramebuffers(1, &target.framebuffer);
  glBindFramebuffer(GL_FRAMEBUFFER, target.framebuffer);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                         target.texture, 0);
  Check(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE,
        "the target FBO of " + std::to_string(width) + " x " +
            std::to_string(height) + " is complete");
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  return target;
}

// Fills the target with magenta, which no pass draws: a draw that went
// elsewhere leaves it
void Clear(const Target& target) {
  glBindFramebuffer(GL_FRAMEBUFFER, target.framebuffer);
  glViewport(0, 0, target.width, target.height);
  glClearColor(1.0f, 0.0f, 1.0f, 1.0f);
  glClear(GL_COLOR_BUFFER_BIT);
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
}

// The target read back, row 0 the first row of the picture
Rgba Read(const Target& target) {
  Rgba pixels(target.width * target.height * 4);
  glBindFramebuffer(GL_FRAMEBUFFER, target.framebuffer);
  glReadPixels(0, 0, target.width, target.height, GL_RGBA, GL_UNSIGNED_BYTE,
               pixels.data());
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  return pixels;
}

int MagentaShare(const Rgba& pixels) {
  int count = 0;
  for (size_t i = 0; i + 3 < pixels.size(); i += 4) {
    count += pixels[i] > 240 && pixels[i + 1] < 16 && pixels[i + 2] > 240;
  }
  return static_cast<int>(100.0 * count / (pixels.size() / 4));
}

double Redness(const unsigned char* p) {
  return p[0] / std::max(1.0, static_cast<double>(p[0]) + p[1]);
}

double RowRedness(const Rgba& pixels, int width, int row, int from, int to) {
  double sum = 0.0;
  for (int x = from; x <= to; x++) {
    sum += Redness(&pixels[(row * width + x) * 4]);
  }
  return sum / (to - from + 1);
}

// The first x of |row| where three pixels in a row are red, -1 when none
int SquareEdge(const Rgba& pixels, int width, int row) {
  for (int x = 0; x + 2 < width; x++) {
    if (RowRedness(pixels, width, row, x, x + 2) > 0.6) {
      return x;
    }
  }
  return -1;
}

// The mean difference of the red and green of two pictures of the same size
// over a rectangle
double MeanDifference(const Rgba& a, int a_width, int a_x0, int a_y0,
                      const Rgba& b, int b_width, int b_x0, int b_y0, int x0,
                      int y0, int width, int height) {
  double sum = 0.0;
  for (int y = y0; y < y0 + height; y++) {
    for (int x = x0; x < x0 + width; x++) {
      const unsigned char* p = &a[((a_y0 + y) * a_width + a_x0 + x) * 4];
      const unsigned char* q = &b[((b_y0 + y) * b_width + b_x0 + x) * 4];
      sum += std::abs(p[0] - q[0]) + std::abs(p[1] - q[1]);
    }
  }
  return sum / (2.0 * width * height);
}

bool DefaultFramebufferBound() {
  GLint bound = -1;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &bound);
  return bound == 0;
}

std::string Fixed(double value) {
  char text[32];
  std::snprintf(text, sizeof(text), "%.2f", value);
  return text;
}

}  // namespace

int main() {
  EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
  EGLint major = 0, minor = 0;
  if (display == EGL_NO_DISPLAY || !eglInitialize(display, &major, &minor)) {
    std::printf("FAIL no EGL display (0x%x)\n", eglGetError());
    return 1;
  }
  eglBindAPI(EGL_OPENGL_ES_API);
  const EGLint config_attributes[] = {
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
      EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_NONE,
  };
  EGLConfig config = nullptr;
  EGLint count = 0;
  if (!eglChooseConfig(display, config_attributes, &config, 1, &count) ||
      count == 0) {
    std::printf("FAIL no OpenGL ES 3.0 config (0x%x)\n", eglGetError());
    return 1;
  }
  const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 3,
                                       EGL_NONE};
  EGLContext context =
      eglCreateContext(display, config, EGL_NO_CONTEXT, context_attributes);
  if (context == EGL_NO_CONTEXT ||
      !eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context)) {
    std::printf("FAIL no OpenGL ES 3.0 context without a surface (0x%x)\n",
                eglGetError());
    return 1;
  }
  std::printf("EGL %d.%d, %s, %s\n", major, minor,
              reinterpret_cast<const char*>(glGetString(GL_VERSION)),
              reinterpret_cast<const char*>(glGetString(GL_RENDERER)));

  {
    SpatialRenderer es2;
    const bool refused = !es2.Prepare(2);
    Check(refused && !es2.error().empty(),
          "an OpenGL ES 2.0 context is refused with a reason: " + es2.error());
  }
  SpatialRenderer spatial;
  Check(spatial.Prepare(3), "the OpenGL ES 3.0 entry points through libepoxy");
  const bool linked = spatial.PreparePrograms();
  Check(linked, std::string("every program compiles and links") +
                    (linked ? "" : ": " + spatial.error()));
  if (!linked) {
    std::printf("checks failed\n");
    return 1;
  }

  std::mt19937 random(20261205);

  // 1. The flat side by side pair
  const int frame_width = 2 * kEyeWidth;
  Rgba frame(frame_width * kEyeHeight * 4);
  {
    const auto background = Dots(&random, (kEyeHeight / 4) * (kEyeWidth / 4));
    const auto square =
        Dots(&random, (kSquareHeight / 4) * (kSquareWidth / 4));
    PaintEye(&frame, frame_width, 0, 0, kEyeWidth, kEyeHeight, kSquareX,
             kSquareY, kSquareWidth, kSquareHeight, background, square);
    PaintEye(&frame, frame_width, kEyeWidth, 0, kEyeWidth, kEyeHeight,
             kSquareX - kDisparity, kSquareY, kSquareWidth, kSquareHeight,
             background, square);
  }
  const GLuint frame_texture = Upload(frame, frame_width, kEyeHeight);

  SpatialSetup flat;
  flat.layout = 0;
  flat.projection = 0;
  flat.quality = 1;
  flat.adaptive = false;
  int32_t out_width = 0, out_height = 0;
  SpatialRenderer::OutputSize(flat, frame_width, kEyeHeight, 640, 360,
                              &out_width, &out_height);
  Check(out_width == kEyeWidth && out_height == kEyeHeight,
        "the output of the flat pair in a 640 x 360 box is one eye's shape: " +
            std::to_string(out_width) + " x " + std::to_string(out_height));
  const Target target = MakeTarget(kEyeWidth, kEyeHeight);
  spatial.set_target_framebuffer(target.framebuffer);

  int64_t now = kSecond;
  const auto draw = [&](const SpatialSetup& setup, GLuint texture,
                        int texture_width, int texture_height, bool new_frame,
                        float viewpoint, const ProjectionView& view,
                        bool show_disparity, const Target& into) {
    SpatialRenderer::Input input;
    input.frame_texture = texture;
    input.frame_width = texture_width;
    input.frame_height = texture_height;
    input.new_frame = new_frame;
    input.viewpoint = viewpoint;
    input.view = view;
    input.show_disparity = show_disparity;
    input.width = into.width;
    input.height = into.height;
    input.now_ns = now;
    Clear(into);
    const bool drawn = spatial.Draw(setup, input);
    Check(DefaultFramebufferBound(), "the default framebuffer bound again");
    return drawn;
  };

  const int middle = kEyeHeight / 2;
  std::vector<Rgba> views;
  for (const float viewpoint : {0.0f, 1.0f, 0.5f}) {
    const bool first = views.empty();
    const std::string name = "p = " + Fixed(viewpoint);
    Check(draw(flat, frame_texture, frame_width, kEyeHeight, first, viewpoint,
               ProjectionView{}, false, target),
          name + ": drawn");
    now += kSecond / 30;
    const Rgba pixels = Read(target);
    const int magenta = MagentaShare(pixels);
    Check(magenta == 0, name + ": the passes drew into the target FBO (" +
                            std::to_string(magenta) +
                            " % of it left as cleared)");
    views.push_back(pixels);
    std::vector<uint32_t> row;
    spatial.ReadRow(target.width, target.height, &row);
    Check(DefaultFramebufferBound(),
          name + ": the default framebuffer bound again after the probe");
    bool same = row.size() == static_cast<size_t>(target.width);
    for (int x = 0; same && x < target.width; x++) {
      const unsigned char* p = &pixels[(middle * target.width + x) * 4];
      const uint32_t pixel = static_cast<uint32_t>(p[0]) |
                             (static_cast<uint32_t>(p[1]) << 8) |
                             (static_cast<uint32_t>(p[2]) << 16) |
                             (static_cast<uint32_t>(p[3]) << 24);
      same = row[x] == pixel;
    }
    Check(same, name + ": the probe's middle row is the target's");
  }
  const auto counters = spatial.TakeCounters();
  Check(counters.stereo && counters.disparity_runs >= 1 &&
            counters.disparity_width == 480 && counters.disparity_height == 270,
        "two eyes matched at MEDIUM, 480 x 270: stereo " +
            std::to_string(counters.stereo) + ", " +
            std::to_string(counters.disparity_runs) + " estimations, " +
            std::to_string(counters.disparity_width) + " x " +
            std::to_string(counters.disparity_height) + ", " +
            (counters.half_float_maps ? "RGBA16F" : "RGBA8") + " maps, " +
            (counters.gpu_timer ? "GPU timer" : "CPU timing"));
  const int left_edge = SquareEdge(views[0], kEyeWidth, middle);
  const int right_edge = SquareEdge(views[1], kEyeWidth, middle);
  Check(left_edge >= 329 && left_edge <= 335,
        "p = 0 is the left eye: the square from x " +
            std::to_string(left_edge) + " (332 in the left eye)");
  Check(right_edge >= 305 && right_edge <= 311,
        "p = 1 is the right eye: the square from x " +
            std::to_string(right_edge) + " (308 in the right eye)");
  // The band of the square, every pixel against each eye of the frame
  const int band_x = 280;
  const int band_width = 240;
  for (int side = 0; side < 2; side++) {
    const Rgba& view = views[side];
    const double own = MeanDifference(view, kEyeWidth, 0, 0, frame,
                                      frame_width, side * kEyeWidth, 0, band_x,
                                      kSquareY, band_width, kSquareHeight);
    const double other = MeanDifference(
        view, kEyeWidth, 0, 0, frame, frame_width, (1 - side) * kEyeWidth, 0,
        band_x, kSquareY, band_width, kSquareHeight);
    Check(own < 8.0 && other > 3.0 * own + 10.0,
          std::string(side == 0 ? "p = 0" : "p = 1") +
              ": the square's band is the " + (side == 0 ? "left" : "right") +
              " eye, mean difference " + Fixed(own) + " against it, " +
              Fixed(other) + " against the other eye");
  }
  const Rgba& half = views[2];
  Check(RowRedness(half, kEyeWidth, middle, 336, 464) > 0.7,
        "half way: inside the square (" +
            Fixed(RowRedness(half, kEyeWidth, middle, 336, 464)) + ")");
  Check(RowRedness(half, kEyeWidth, middle, 310, 318) < 0.4,
        "half way: background before the square (" +
            Fixed(RowRedness(half, kEyeWidth, middle, 310, 318)) + ")");
  Check(RowRedness(half, kEyeWidth, middle, 482, 490) < 0.4,
        "half way: background after the square (" +
            Fixed(RowRedness(half, kEyeWidth, middle, 482, 490)) + ")");

  // The disparity map instead of the view
  Check(draw(flat, frame_texture, frame_width, kEyeHeight, false, 0.5f,
             ProjectionView{}, true, target),
        "the disparity map drawn");
  {
    const Rgba map = Read(target);
    double square = 0.0, background = 0.0;
    for (int x = 350; x <= 470; x++) {
      square += map[(middle * kEyeWidth + x) * 4 + 1];
    }
    for (int x = 20; x <= 300; x++) {
      background += map[(middle * kEyeWidth + x) * 4 + 1];
    }
    square /= 121.0;
    background /= 281.0;
    Check(square > background + 40.0 && std::abs(background - 128.0) < 25.0,
          "the disparity map: the square nearer (" + Fixed(square) +
              ") than the background at disparity 0 (" + Fixed(background) +
              ")");
  }

  // The settling runs of a paused picture end
  spatial.TakeCounters();
  int settles = 0;
  for (int i = 0; i < 10 && spatial.NextSettleNs() > 0; i++) {
    now = std::max(now + kSecond / 60, spatial.NextSettleNs());
    draw(flat, frame_texture, frame_width, kEyeHeight, false, 0.5f,
         ProjectionView{}, false, target);
    settles++;
  }
  const auto settled = spatial.TakeCounters();
  Check(spatial.NextSettleNs() == 0 && settled.settle_runs >= 1,
        "the paused picture settles, then asks for nothing: " +
            std::to_string(settled.settle_runs) + " settling runs in " +
            std::to_string(settles) + " draws");

  // 2. A top and bottom 3D 360 frame against renderer C's view of each eye
  const int sphere_height = 2 * kSphereEyeHeight;
  Rgba sphere(kSphereWidth * sphere_height * 4);
  {
    const auto background =
        Dots(&random, (kSphereEyeHeight / 4) * (kSphereWidth / 4));
    const auto square =
        Dots(&random, (kSphereSquareHeight / 4) * (kSphereSquareWidth / 4));
    PaintEye(&sphere, kSphereWidth, 0, 0, kSphereWidth, kSphereEyeHeight,
             kSphereSquareX, kSphereSquareY, kSphereSquareWidth,
             kSphereSquareHeight, background, square);
    PaintEye(&sphere, kSphereWidth, 0, kSphereEyeHeight, kSphereWidth,
             kSphereEyeHeight, kSphereSquareX - kSphereDisparity,
             kSphereSquareY, kSphereSquareWidth, kSphereSquareHeight,
             background, square);
  }
  const GLuint sphere_texture = Upload(sphere, kSphereWidth, sphere_height);
  SpatialSetup stereo360;
  stereo360.layout = 1;
  stereo360.projection = 1;
  stereo360.quality = 1;
  stereo360.adaptive = false;
  ProjectionView ahead;
  ahead.yaw = 0.0f;
  ahead.pitch = 0.0f;
  ahead.fov = 90.0f;
  ahead.sharp = false;
  const Target sphere_target = MakeTarget(640, 360);
  spatial.set_target_framebuffer(sphere_target.framebuffer);
  std::vector<Rgba> sphere_views;
  for (const float viewpoint : {0.0f, 1.0f}) {
    Check(draw(stereo360, sphere_texture, kSphereWidth, sphere_height,
               sphere_views.empty(), viewpoint, ahead, false, sphere_target),
          "3D 360 at p = " + Fixed(viewpoint) + ": drawn");
    now += kSecond / 30;
    sphere_views.push_back(Read(sphere_target));
    Check(MagentaShare(sphere_views.back()) == 0,
          "3D 360 at p = " + Fixed(viewpoint) + ": into the target FBO");
  }
  ProjectionRenderer projection;
  Check(projection.Prepare(3) && projection.PrepareProgram(0),
        "renderer C's equirectangular pass for the reference views");
  const Target reference = MakeTarget(640, 360);
  projection.set_target_framebuffer(reference.framebuffer);
  std::vector<Rgba> eye_views;
  for (int eye = 0; eye < 2; eye++) {
    ProjectionSetup setup;
    setup.kind = 0;
    const float rect[4] = {0.0f, eye * 0.5f, 1.0f, 0.5f};
    std::copy(rect, rect + 4, setup.eye);
    ProjectionFrame source{sphere_texture, kSphereWidth, sphere_height};
    Clear(reference);
    Check(projection.DrawFrame(source, setup, ahead, 640, 360),
          std::string("renderer C's view of the ") +
              (eye == 0 ? "top" : "bottom") + " eye");
    eye_views.push_back(Read(reference));
  }
  // The square ahead covers about x 250 to 390 of the view: the band around it
  for (int side = 0; side < 2; side++) {
    const double own =
        MeanDifference(sphere_views[side], 640, 0, 0, eye_views[side], 640, 0,
                       0, 200, 120, 240, 120);
    const double other =
        MeanDifference(sphere_views[side], 640, 0, 0, eye_views[1 - side],
                       640, 0, 0, 200, 120, 240, 120);
    Check(own < 10.0 && other > 2.0 * own + 8.0,
          std::string("3D 360 at p = ") + (side == 0 ? "0" : "1") +
              ": renderer C's view of the " + (side == 0 ? "top" : "bottom") +
              " eye, mean difference " + Fixed(own) + " against it, " +
              Fixed(other) + " against the other eye");
  }

  // 3. A VR180 eye: the picture ahead, black behind
  SpatialSetup vr180;
  vr180.layout = 0;
  vr180.projection = 1;
  vr180.half_sphere = true;
  vr180.quality = 1;
  vr180.adaptive = false;
  for (const float yaw : {0.0f, 180.0f}) {
    ProjectionView view;
    view.yaw = yaw;
    view.fov = 60.0f;
    view.sharp = false;
    Check(draw(vr180, frame_texture, frame_width, kEyeHeight, true, 0.5f, view,
               false, sphere_target),
          "VR180 yaw " + Fixed(yaw) + ": drawn");
    now += kSecond / 30;
    const Rgba pixels = Read(sphere_target);
    const unsigned char* centre = &pixels[(180 * 640 + 320) * 4];
    const int sum = centre[0] + centre[1] + centre[2];
    if (yaw == 0.0f) {
      Check(MagentaShare(pixels) == 0 && centre[0] + centre[1] > 60,
            "VR180 ahead shows the picture (" + std::to_string(sum) + ")");
    } else {
      Check(sum < 12, "VR180 behind is black (" + std::to_string(sum) + ")");
    }
  }

  spatial.Release();
  projection.Release();
  for (const Target* t : {&target, &sphere_target, &reference}) {
    glDeleteFramebuffers(1, &t->framebuffer);
    glDeleteTextures(1, &t->texture);
  }
  glDeleteTextures(1, &frame_texture);
  glDeleteTextures(1, &sphere_texture);
  eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglDestroyContext(display, context);
  eglTerminate(display);
  std::printf("%s\n", failures == 0 ? "all checks passed" : "checks failed");
  return failures == 0 ? 0 : 1;
}
