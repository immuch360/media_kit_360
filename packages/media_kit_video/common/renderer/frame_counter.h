// Immuch360: the frame counter of a video output (IMMUCH360-NOTE.md, patch
// 25).
//
// How many new video frames each Flutter frame shows. Flutter takes the
// texture of a player once for each of its frames that paints the texture
// after the plugin marked a new picture (the texture callback on Windows,
// TextureGL's populate on Linux). Between two takes mpv may have drawn no new
// video frame into the texture (the take shows the same video frame again: a
// view that changed, a redraw), one (shown), or several (the newest is shown,
// the ones before it were drawn over and never seen: dropped here, besides
// the frames mpv itself drops, which it counts in frame-drop-count). Frames
// drawn after the last take wait for the next one (pending).
//
// The counter is off until Dart reads it the first time (VideoFrameCounter in
// lib/src/frame_counts.dart): a player nobody measures draws exactly as
// before, without the reads of mpv's next frame and A/V offset the plugins add
// for it. Each read gives the counts since the previous read and starts a new
// span; pending frames carry over, so that over all the reads every new frame
// is shown, dropped or still pending.
//
// It counts what reaches the texture. It says nothing of what the screen
// showed: the compositor of the system may still repeat or skip a frame of
// Flutter. No Windows header here: test/frame_counter_test.cc builds it with
// any C++17 compiler.

#ifndef FRAME_COUNTER_H_
#define FRAME_COUNTER_H_

#include <atomic>
#include <cmath>
#include <cstdint>
#include <mutex>

namespace frame_counter {

// The flags of mpv_render_frame_info (mpv's render.h), copied so that this
// file needs no header of mpv; the plugins check them against mpv's own
constexpr uint64_t kInfoPresent = uint64_t{1} << 0;
constexpr uint64_t kInfoRedraw = uint64_t{1} << 1;
constexpr uint64_t kInfoRepeat = uint64_t{1} << 2;

// Whether the frame mpv is about to hand over (MPV_RENDER_PARAM_NEXT_FRAME_INFO
// read before the render call) is a new video frame: there is one, and it is
// neither the frame shown drawn again (a redraw: a resize, an option) nor a
// repetition of display sync
inline bool IsNewFrame(uint64_t flags) {
  return (flags & kInfoPresent) != 0 &&
         (flags & (kInfoRedraw | kInfoRepeat)) == 0;
}

// What a read gives: the counts of the span since the previous read
struct Counts {
  // False at the first read, which starts the counter: nothing counted yet
  bool armed = false;
  int64_t span_ns = 0;
  // Takes of the texture by Flutter, and how they went: with at least one new
  // video frame (shown) or with none (repeated)
  int64_t takes = 0;
  int64_t shown = 0;
  int64_t repeated = 0;
  // New video frames drawn into the texture; drawn over before a take
  // (dropped); drawn after the last take (pending, at the time of the read)
  int64_t new_frames = 0;
  int64_t dropped = 0;
  int64_t pending = 0;
  // The most new frames one take found (the pending ones of the previous span
  // included)
  int64_t most_per_take = 0;
  // mpv's A/V offset (the avsync property) read with each new frame, in
  // milliseconds: the last, the mean, the one farthest from zero with its sign
  int64_t av_samples = 0;
  double av_last_ms = 0.0;
  double av_mean_ms = 0.0;
  double av_largest_ms = 0.0;
};

class FrameCounter {
 public:
  // Whether a read started the counter: the plugins ask before they read
  // mpv's next frame, so that a player nobody measures pays nothing
  bool armed() const { return armed_.load(std::memory_order_relaxed); }

  // mpv drew a new video frame into the texture (or into renderer C's
  // intermediate texture, from which the next view is drawn)
  void NewFrame() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!armed_) {
      return;
    }
    span_.new_frames++;
    pending_++;
  }

  // mpv's A/V offset, in seconds, read with a new frame; not a number (mpv
  // gave none: no audio) is left out
  void AvOffset(double seconds) {
    if (std::isnan(seconds)) {
      return;
    }
    const double ms = seconds * 1000.0;
    std::lock_guard<std::mutex> lock(mutex_);
    if (!armed_) {
      return;
    }
    span_.av_samples++;
    span_.av_last_ms = ms;
    av_sum_ms_ += ms;
    if (std::abs(ms) > std::abs(span_.av_largest_ms)) {
      span_.av_largest_ms = ms;
    }
  }

  // Flutter took the texture for one of its frames
  void Taken() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!armed_) {
      return;
    }
    span_.takes++;
    if (pending_ == 0) {
      span_.repeated++;
      return;
    }
    span_.shown++;
    span_.dropped += pending_ - 1;
    if (pending_ > span_.most_per_take) {
      span_.most_per_take = pending_;
    }
    pending_ = 0;
  }

  // The counts since the previous read, at |now_ns| (a steady clock); the
  // first read starts the counter and gives nothing
  Counts Read(int64_t now_ns) {
    std::lock_guard<std::mutex> lock(mutex_);
    Counts counts = span_;
    counts.armed = armed_;
    counts.pending = pending_;
    counts.span_ns = armed_ ? now_ns - start_ns_ : 0;
    if (counts.av_samples > 0) {
      counts.av_mean_ms = av_sum_ms_ / static_cast<double>(counts.av_samples);
    }
    armed_ = true;
    start_ns_ = now_ns;
    span_ = Counts{};
    av_sum_ms_ = 0.0;
    return counts;
  }

 private:
  std::mutex mutex_;
  std::atomic<bool> armed_{false};
  int64_t start_ns_ = 0;
  int64_t pending_ = 0;
  double av_sum_ms_ = 0.0;
  Counts span_;
};

}  // namespace frame_counter

#endif  // FRAME_COUNTER_H_
