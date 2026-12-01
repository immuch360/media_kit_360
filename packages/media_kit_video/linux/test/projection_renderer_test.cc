// Immuch360: the check of renderer C as the Linux plugin builds it
// (IMMUCH360-NOTE.md, patch 19), on Mesa without a window: the shared
// common/renderer/projection_renderer.cc compiled with PROJECTION_RENDERER_EPOXY
// (its OpenGL calls through libepoxy), in an OpenGL ES 3.0 context without a
// surface, as the plugin's isolated context is. The passes of the three
// projections and of the flat film compile and link; an equirectangular frame
// whose colour gives its own longitude (red) and latitude (green) is drawn
// into the FBO of a texture, as TextureGL's; at every eighth pixel the
// colour read back is the direction a sphere seen from its centre shows there
// (yaw positive to the right, pitch positive up, the first row of the output
// the top of the view), for views turned by known angles; a row of the view is
// no row of the frame (a flat pan would show one latitude along a row); the
// probe reads the target FBO; the default framebuffer is bound again after.
//
// Built and run by the Linux job of .github/workflows/ci.yml, from linux/:
//   g++ -std=c++17 -Wall -Wextra -Werror -DPROJECTION_RENDERER_EPOXY
//     -I../common/renderer test/projection_renderer_test.cc
//     ../common/renderer/projection_renderer.cc $(pkg-config --cflags --libs epoxy)
//   LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless ./a.out

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

#include "projection_renderer.h"
#include "projection_view.h"

namespace {

int failures = 0;

void Check(bool condition, const std::string& what) {
  std::printf("%s %s\n", condition ? "ok  " : "FAIL", what.c_str());
  if (!condition) {
    failures++;
  }
}

constexpr double kPi = 3.14159265358979323846;
constexpr int kFrameWidth = 1024;
constexpr int kFrameHeight = 512;
constexpr int kOutputWidth = 320;
constexpr int kOutputHeight = 180;

// The direction the pass shows at output pixel (x, y), y the row from the
// first one (the top of the view): longitude and latitude in degrees
void Expected(const ProjectionView& view, int x, int y, double* lon,
              double* lat) {
  double rows[9];
  projection_view::YawPitchRows(view.yaw, view.pitch, rows);
  double tangents[4];
  projection_view::SymmetricTangents(
      view.fov, static_cast<double>(kOutputWidth) / kOutputHeight, tangents);
  const double tx = (x + 0.5) / kOutputWidth;
  const double ty = (y + 0.5) / kOutputHeight;
  const double ray[3] = {tangents[0] + (tangents[1] - tangents[0]) * tx,
                         tangents[2] + (tangents[3] - tangents[2]) * ty, 1.0};
  double d[3];
  for (int i = 0; i < 3; i++) {
    d[i] = rows[i * 3] * ray[0] + rows[i * 3 + 1] * ray[1] +
           rows[i * 3 + 2] * ray[2];
  }
  const double n = std::sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
  *lon = std::atan2(d[0], d[2]) * 180.0 / kPi;
  *lat = std::asin(d[1] / n) * 180.0 / kPi;
}

double Wrap(double degrees) {
  while (degrees > 180.0) degrees -= 360.0;
  while (degrees < -180.0) degrees += 360.0;
  return degrees;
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
      // The default asks for windows, which a display without one has not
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
    ProjectionRenderer es2;
    Check(!es2.Prepare(2) && !es2.error().empty(),
          "an OpenGL ES 2.0 context is refused with a reason: " + es2.error());
  }
  ProjectionRenderer renderer;
  Check(renderer.Prepare(3), "the OpenGL ES 3.0 entry points through libepoxy");
  for (int kind : {0, 1, 2, 4}) {
    const bool linked = renderer.PrepareProgram(kind);
    Check(linked, "the pass of kind " + std::to_string(kind) +
                      " compiles and links" +
                      (linked ? "" : ": " + renderer.error()));
  }

  ProjectionSetup setup;
  Check(renderer.EnsureFrame(kFrameWidth, kFrameHeight, setup) &&
            renderer.frame_width() == kFrameWidth &&
            renderer.frame_height() == kFrameHeight,
        "the intermediate texture at the video's size");
  // The frame: red the longitude (u), green the latitude (up), blue constant
  std::vector<unsigned char> frame(kFrameWidth * kFrameHeight * 4);
  for (int y = 0; y < kFrameHeight; y++) {
    for (int x = 0; x < kFrameWidth; x++) {
      unsigned char* p = &frame[(y * kFrameWidth + x) * 4];
      p[0] = static_cast<unsigned char>(
          std::lround(255.0 * (x + 0.5) / kFrameWidth));
      p[1] = static_cast<unsigned char>(
          std::lround(255.0 * (1.0 - (y + 0.5) / kFrameHeight)));
      p[2] = 128;
      p[3] = 255;
    }
  }
  glBindTexture(GL_TEXTURE_2D, renderer.frame_texture());
  glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, kFrameWidth, kFrameHeight, GL_RGBA,
                  GL_UNSIGNED_BYTE, frame.data());
  glBindTexture(GL_TEXTURE_2D, 0);
  renderer.set_has_frame(true);

  // The texture Flutter shows and its FBO, as TextureGL makes them
  GLuint target = 0, framebuffer = 0;
  glGenTextures(1, &target);
  glBindTexture(GL_TEXTURE_2D, target);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, kOutputWidth, kOutputHeight, 0,
               GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
  glBindTexture(GL_TEXTURE_2D, 0);
  glGenFramebuffers(1, &framebuffer);
  glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                         target, 0);
  Check(glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE,
        "the target FBO is complete");
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  renderer.set_target_framebuffer(framebuffer);

  struct Case {
    float yaw, pitch, fov;
  };
  const Case cases[] = {
      {0, 0, 90}, {30, 0, 90}, {60, 0, 90}, {30, 30, 90}, {-120, -25, 70},
  };
  std::vector<unsigned char> pixels(kOutputWidth * kOutputHeight * 4);
  for (const auto& c : cases) {
    ProjectionView view;
    view.yaw = c.yaw;
    view.pitch = c.pitch;
    view.fov = c.fov;
    char name[96];
    std::snprintf(name, sizeof(name), "yaw %.0f pitch %.0f fov %.0f", c.yaw,
                  c.pitch, c.fov);
    Check(renderer.DrawView(setup, view, kOutputWidth, kOutputHeight),
          std::string("the view ") + name + " is drawn");
    GLint bound = -1;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &bound);
    Check(bound == 0, std::string("the default framebuffer bound again after ") + name);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glReadPixels(0, 0, kOutputWidth, kOutputHeight, GL_RGBA, GL_UNSIGNED_BYTE,
                 pixels.data());
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    double worst = 0.0, sum = 0.0;
    int samples = 0;
    for (int y = 4; y < kOutputHeight; y += 8) {
      for (int x = 4; x < kOutputWidth; x += 8) {
        double lon = 0, lat = 0;
        Expected(view, x, y, &lon, &lat);
        // The seam behind, where the frame's last and first columns blend
        if (std::abs(lon) > 170.0) {
          continue;
        }
        const unsigned char* p = &pixels[(y * kOutputWidth + x) * 4];
        const double seen_lon = (p[0] / 255.0 - 0.5) * 360.0;
        const double seen_lat = (p[1] / 255.0 - 0.5) * 180.0;
        const double error =
            std::max(std::abs(Wrap(seen_lon - lon)) * std::cos(lat * kPi / 180.0),
                     std::abs(seen_lat - lat));
        worst = std::max(worst, error);
        sum += error;
        samples++;
      }
    }
    char line[512];
    std::snprintf(line, sizeof(line),
                  "%s: the sphere's direction at %d pixels, mean error %.2f, "
                  "worst %.2f degrees",
                  name, samples, sum / std::max(1, samples), worst);
    Check(samples > 500 && worst < 2.0, line);
    // A row of the view is a curve of the frame: the top row's middle and its
    // ends are not at the same latitude, as they would be in a flat pan
    if (c.pitch == 0) {
      double middle_lon, middle_lat, corner_lon, corner_lat;
      Expected(view, kOutputWidth / 2, 0, &middle_lon, &middle_lat);
      Expected(view, 0, 0, &corner_lon, &corner_lat);
      const unsigned char* m = &pixels[(kOutputWidth / 2) * 4];
      const unsigned char* k = &pixels[0];
      const double seen_middle = (m[1] / 255.0 - 0.5) * 180.0;
      const double seen_corner = (k[1] / 255.0 - 0.5) * 180.0;
      std::snprintf(line, sizeof(line),
                    "%s: the top row bends, latitude %.1f in its middle, %.1f "
                    "at its end (sphere: %.1f and %.1f)",
                    name, seen_middle, seen_corner, middle_lat, corner_lat);
      Check(seen_middle - seen_corner > 8.0, line);
    }
    // The probe reads the target FBO: its centre is the pixel read back there
    renderer.DrawView(setup, view, kOutputWidth, kOutputHeight);
    uint32_t probe[5] = {0, 0, 0, 0, 0};
    renderer.ReadProbe(kOutputWidth, kOutputHeight, probe);
    uint32_t centre = 0;
    const unsigned char* q =
        &pixels[((kOutputHeight / 2) * kOutputWidth + kOutputWidth / 2) * 4];
    centre = static_cast<uint32_t>(q[0]) | (static_cast<uint32_t>(q[1]) << 8) |
             (static_cast<uint32_t>(q[2]) << 16) |
             (static_cast<uint32_t>(q[3]) << 24);
    Check(probe[0] == centre, std::string("the probe reads the target FBO for ") + name);
  }

  renderer.Release();
  glDeleteFramebuffers(1, &framebuffer);
  glDeleteTextures(1, &target);
  eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglDestroyContext(display, context);
  eglTerminate(display);
  std::printf("%s\n", failures == 0 ? "all checks passed" : "checks failed");
  return failures == 0 ? 0 : 1;
}
