// Immuch360: the reference pictures of renderer C's stitches (IMMUCH360-NOTE.md,
// patch 22), drawn by the shared common/renderer/projection_renderer.cc as the
// Linux plugin builds it (PROJECTION_RENDERER_EPOXY), on Mesa without a window,
// in an OpenGL ES 3.0 context without a surface. The macOS test
// (macos/test/spatial/main.swift) draws the same frames and views with the Metal
// port of the stitches and compares its pictures with these, pixel for pixel.
//
// Each fixture of common/renderer/test/stitch_fixtures.txt (written from the
// rawProjection JSONs of common/renderer/test/stitch_fixtures by
// test/sphere/stitch_fixtures_test.dart, as the plugin's Dart sends them): the
// kind, the streams in the frame, which are decoded, the frame's size and the
// uniforms by name, and for a stabilised frame its correction (patch 23). The
// frame is a pattern every system computes the same way
// with integers (StitchPattern below and in main.swift): red across the frame,
// green down it, blue a triangle wave along x + 2y, so that a texel moved
// shows. Each view of the file's list is drawn into the FBO of a texture, as
// TextureGL's, read back and written as a binary PPM, <fixture>-<view>.ppm in
// OUT, with index.txt (one line per picture, then the renderer's name).
//
// Built and run by the job "Renderer C's stitch reference" of
// .github/workflows/ci.yml, from linux/:
//   g++ -std=c++17 -Wall -Wextra -Werror -DPROJECTION_RENDERER_EPOXY
//     -I../common/renderer test/stitch_reference.cc
//     ../common/renderer/projection_renderer.cc $(pkg-config --cflags --libs epoxy)
//   LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless ./a.out FIXTURES OUT
// Exits with 1 when a fixture could not be read or drawn, or when a picture is
// black where its frame is seen (the checks of the pictures themselves are the
// macOS test's).

#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "projection_renderer.h"
#include "projection_view.h"
#include "stabilization.h"

namespace {

int failures = 0;

void Check(bool condition, const std::string& what) {
  std::printf("%s %s\n", condition ? "ok  " : "FAIL", what.c_str());
  if (!condition) {
    failures++;
  }
}

struct View {
  std::string name;
  float yaw = 0, pitch = 0, fov = 90;
  bool sharp = true;
  int width = 0, height = 0;
};

struct Fixture {
  std::string name;
  int kind = 0;
  int tracks = 1;
  float enabled[2] = {1, 1};
  int frame_width = 0, frame_height = 0;
  std::map<std::string, std::vector<float>> uniforms;
  // Patch 23: the correction of a stabilised frame (w, x, y, z), empty for
  // none
  std::vector<double> correction;
};

// The frame's pattern at (x, y) of a frame of width w and height h: what
// main.swift computes too
void StitchPattern(int x, int y, int w, int h, unsigned char* rgba) {
  const int t = (x + 2 * y) % 64;
  const int wave = (t < 32 ? t : 64 - t) * 8;
  rgba[0] = static_cast<unsigned char>(x * 255 / (w - 1));
  rgba[1] = static_cast<unsigned char>(y * 255 / (h - 1));
  rgba[2] = static_cast<unsigned char>(wave > 255 ? 255 : wave);
  rgba[3] = 255;
}

bool Read(const std::string& path, std::vector<View>* views,
          std::vector<Fixture>* fixtures) {
  std::ifstream in(path);
  if (!in) {
    return false;
  }
  std::string line;
  Fixture* current = nullptr;
  while (std::getline(in, line)) {
    std::istringstream words(line);
    std::string head;
    if (!(words >> head) || head[0] == '#') {
      continue;
    }
    if (head == "view") {
      View view;
      int sharp = 1;
      words >> view.name >> view.yaw >> view.pitch >> view.fov >> sharp >>
          view.width >> view.height;
      view.sharp = sharp != 0;
      views->push_back(view);
    } else if (head == "fixture") {
      fixtures->emplace_back();
      current = &fixtures->back();
      words >> current->name;
    } else if (current == nullptr) {
      return false;
    } else if (head == "kind") {
      words >> current->kind;
    } else if (head == "tracks") {
      words >> current->tracks;
    } else if (head == "enabled") {
      words >> current->enabled[0] >> current->enabled[1];
    } else if (head == "frame") {
      words >> current->frame_width >> current->frame_height;
    } else if (head == "uniform") {
      std::string name;
      words >> name;
      std::vector<float> values;
      std::string value;
      while (words >> value) {
        values.push_back(std::strtof(value.c_str(), nullptr));
      }
      current->uniforms[name] = values;
    } else if (head == "correction") {
      double value = 0.0;
      while (words >> value) {
        current->correction.push_back(value);
      }
    } else if (head == "end") {
      current = nullptr;
    }
  }
  return !views->empty() && !fixtures->empty();
}

bool WritePpm(const std::string& path, int width, int height,
              const std::vector<unsigned char>& rgba) {
  std::FILE* file = std::fopen(path.c_str(), "wb");
  if (file == nullptr) {
    return false;
  }
  std::fprintf(file, "P6\n%d %d\n255\n", width, height);
  // The first row read back is the top of the view (renderer C's convention)
  for (int i = 0; i < width * height; i++) {
    std::fwrite(&rgba[i * 4], 1, 3, file);
  }
  std::fclose(file);
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc != 3) {
    std::printf("stitch_reference FIXTURES OUT\n");
    return 2;
  }
  std::vector<View> views;
  std::vector<Fixture> fixtures;
  if (!Read(argv[1], &views, &fixtures)) {
    std::printf("FAIL cannot read the fixtures of %s\n", argv[1]);
    return 1;
  }
  const std::string out = argv[2];

  EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
  EGLint major = 0, minor = 0;
  if (display == EGL_NO_DISPLAY || !eglInitialize(display, &major, &minor)) {
    std::printf("FAIL no EGL display (0x%x)\n", eglGetError());
    return 1;
  }
  eglBindAPI(EGL_OPENGL_ES_API);
  const EGLint config_attributes[] = {
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
      EGL_NONE,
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
  const std::string gl_renderer =
      reinterpret_cast<const char*>(glGetString(GL_RENDERER));
  std::printf("EGL %d.%d, %s, %s\n", major, minor,
              reinterpret_cast<const char*>(glGetString(GL_VERSION)),
              gl_renderer.c_str());

  std::ofstream index(out + "/index.txt");
  for (const auto& fixture : fixtures) {
    ProjectionRenderer renderer;
    Check(renderer.Prepare(3), fixture.name + ": the OpenGL ES 3.0 entry points");
    ProjectionSetup setup;
    setup.kind = fixture.kind;
    setup.tracks = fixture.tracks;
    setup.enabled[0] = fixture.enabled[0];
    setup.enabled[1] = fixture.enabled[1];
    setup.uniforms = fixture.uniforms;
    Check(renderer.PrepareProgram(fixture.kind),
          fixture.name + ": the pass of kind " + std::to_string(fixture.kind) +
              " links " + renderer.error());
    const int w = fixture.frame_width;
    const int h = fixture.frame_height;
    if (!renderer.EnsureFrame(w, h, setup) || renderer.frame_width() != w ||
        renderer.frame_height() != h) {
      Check(false, fixture.name + ": the intermediate texture at the frame's size");
      continue;
    }
    std::vector<unsigned char> frame(static_cast<size_t>(w) * h * 4);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        StitchPattern(x, y, w, h, &frame[(static_cast<size_t>(y) * w + x) * 4]);
      }
    }
    glBindTexture(GL_TEXTURE_2D, renderer.frame_texture());
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE,
                    frame.data());
    glBindTexture(GL_TEXTURE_2D, 0);
    renderer.set_has_frame(true);
    // Patch 23: a fixture turned by a stabilisation correction is drawn with
    // the uCorrection renderer C takes from a table of that one frame
    float correction[9] = {};
    bool corrected = false;
    if (!fixture.correction.empty()) {
      std::string reason;
      auto table = stabilization::Table::Of({0}, fixture.correction, &reason);
      Check(table != nullptr, fixture.name + ": the correction " + reason);
      if (table != nullptr) {
        table->SampleMatrixAt(0, correction);
        corrected = true;
      }
    }

    for (const auto& view : views) {
      GLuint target = 0, framebuffer = 0;
      glGenTextures(1, &target);
      glBindTexture(GL_TEXTURE_2D, target);
      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, view.width, view.height, 0,
                   GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
      glBindTexture(GL_TEXTURE_2D, 0);
      glGenFramebuffers(1, &framebuffer);
      glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
      glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                             GL_TEXTURE_2D, target, 0);
      glBindFramebuffer(GL_FRAMEBUFFER, 0);
      renderer.set_target_framebuffer(framebuffer);
      ProjectionView projection_view;
      projection_view.yaw = view.yaw;
      projection_view.pitch = view.pitch;
      projection_view.fov = view.fov;
      projection_view.sharp = view.sharp;
      const std::string name = fixture.name + "-" + view.name;
      const bool drawn =
          renderer.DrawView(setup, projection_view, view.width, view.height, 0,
                            corrected ? correction : nullptr);
      std::vector<unsigned char> pixels(
          static_cast<size_t>(view.width) * view.height * 4);
      glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
      glPixelStorei(GL_PACK_ALIGNMENT, 1);
      glReadPixels(0, 0, view.width, view.height, GL_RGBA, GL_UNSIGNED_BYTE,
                   pixels.data());
      glBindFramebuffer(GL_FRAMEBUFFER, 0);
      size_t black = 0;
      for (size_t i = 0; i < pixels.size(); i += 4) {
        if (pixels[i] < 4 && pixels[i + 1] < 4 && pixels[i + 2] < 4) {
          black++;
        }
      }
      const double black_share =
          static_cast<double>(black) / (static_cast<size_t>(view.width) * view.height);
      const bool written = WritePpm(out + "/" + name + ".ppm", view.width,
                                    view.height, pixels);
      char line[256];
      std::snprintf(line, sizeof(line), "%s: drawn and written, %.1f %% black",
                    name.c_str(), 100.0 * black_share);
      // A fixture with both streams decoded sees every direction
      const bool all_seen = fixture.enabled[0] > 0.5f && fixture.enabled[1] > 0.5f;
      Check(drawn && written && (!all_seen || black_share < 0.01), line);
      index << name << ".ppm " << view.width << " " << view.height << "\n";
      glDeleteFramebuffers(1, &framebuffer);
      glDeleteTextures(1, &target);
    }
    renderer.Release();
  }
  index << "renderer " << gl_renderer << "\n";
  index.close();
  eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglDestroyContext(display, context);
  eglTerminate(display);
  std::printf("%s\n", failures == 0 ? "all checks passed" : "checks failed");
  return failures == 0 ? 0 : 1;
}
