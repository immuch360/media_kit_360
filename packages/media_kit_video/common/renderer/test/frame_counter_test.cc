// Immuch360: the tests of frame_counter.h (IMMUCH360-NOTE.md, patch 25), any
// C++17 compiler, no Windows header: run by the analyze job of the CI.
//
//   g++ -std=c++17 -Wall -Wextra -I.. frame_counter_test.cc -o test && ./test
//
// The counter is fed as the plugins feed it: |NewFrame| after mpv drew a new
// video frame into the texture (or the intermediate texture of renderer C),
// |Taken| each time Flutter takes the texture for one of its frames, |Read|
// from the method call of Dart. The sequences below are written by hand, with
// the answer each one must give.

#include "../frame_counter.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <vector>

namespace {

int failures = 0;
int checks = 0;

void Check(bool ok, const std::string& what) {
  checks++;
  if (!ok) {
    failures++;
    std::printf("FAILED: %s\n", what.c_str());
  }
}

void Equal(int64_t expected, int64_t actual, const std::string& what) {
  Check(expected == actual, what + ": expected " + std::to_string(expected) +
                                ", got " + std::to_string(actual));
}

void Near(double expected, double actual, double tolerance,
          const std::string& what) {
  Check(std::abs(expected - actual) <= tolerance,
        what + ": expected " + std::to_string(expected) + ", got " +
            std::to_string(actual));
}

constexpr int64_t kMs = 1000000;

void NothingIsCountedBeforeTheFirstRead() {
  frame_counter::FrameCounter counter;
  Check(!counter.armed(), "a new counter is not armed");
  counter.NewFrame();
  counter.Taken();
  counter.AvOffset(0.040);
  const auto first = counter.Read(1000 * kMs);
  Check(!first.armed, "the first read says the counter starts now");
  Equal(0, first.takes, "takes before the first read");
  Equal(0, first.new_frames, "new frames before the first read");
  Equal(0, first.av_samples, "A/V offsets before the first read");
  Equal(0, first.span_ns, "span of the first read");
  Check(counter.armed(), "armed by the first read");
  const auto second = counter.Read(1500 * kMs);
  Check(second.armed, "the second read counts");
  Equal(500 * kMs, second.span_ns, "span since the first read");
  Equal(0, second.takes, "nothing came since");
}

void OneNewFrameATakeIsShown() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  for (int i = 0; i < 30; i++) {
    counter.NewFrame();
    counter.Taken();
  }
  const auto counts = counter.Read(1000 * kMs);
  Equal(30, counts.takes, "takes");
  Equal(30, counts.new_frames, "new frames");
  Equal(30, counts.shown, "shown");
  Equal(0, counts.repeated, "repeated");
  Equal(0, counts.dropped, "dropped");
  Equal(0, counts.pending, "pending");
  Equal(1, counts.most_per_take, "most new frames in one take");
}

// A 30 frames a second video in a window that Flutter draws at 60: every
// other take finds no new frame
void ATakeWithoutANewFrameIsARepeat() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  for (int i = 0; i < 60; i++) {
    if (i % 2 == 0) {
      counter.NewFrame();
    }
    counter.Taken();
  }
  const auto counts = counter.Read(1000 * kMs);
  Equal(60, counts.takes, "takes");
  Equal(30, counts.new_frames, "new frames");
  Equal(30, counts.shown, "shown");
  Equal(30, counts.repeated, "repeated");
  Equal(0, counts.dropped, "dropped");
}

// Three new frames drawn before one take: the newest is shown, the two
// before it were drawn over and never seen
void FramesDrawnOverBeforeATakeAreDropped() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  counter.NewFrame();
  counter.NewFrame();
  counter.NewFrame();
  counter.Taken();
  counter.NewFrame();
  counter.Taken();
  counter.NewFrame();
  counter.NewFrame();
  counter.Taken();
  const auto counts = counter.Read(100 * kMs);
  Equal(3, counts.takes, "takes");
  Equal(6, counts.new_frames, "new frames");
  Equal(3, counts.shown, "shown");
  Equal(3, counts.dropped, "dropped (2 + 0 + 1)");
  Equal(0, counts.repeated, "repeated");
  Equal(3, counts.most_per_take, "most new frames in one take");
}

// A frame drawn after the last take is pending: the next read shows it,
// and new frames + pending before = shown + dropped + pending after
void AFrameNotYetTakenIsPendingAcrossReads() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  counter.NewFrame();
  counter.Taken();
  counter.NewFrame();
  counter.NewFrame();
  const auto first = counter.Read(100 * kMs);
  Equal(3, first.new_frames, "new frames of the first window");
  Equal(1, first.shown, "shown in the first window");
  Equal(2, first.pending, "pending at the first read");
  Equal(3, first.shown + first.dropped + first.pending, "the first window adds up");
  counter.Taken();
  const auto second = counter.Read(200 * kMs);
  Equal(0, second.new_frames, "no new frame in the second window");
  Equal(1, second.takes, "takes of the second window");
  Equal(1, second.shown, "the pending frame shown");
  Equal(1, second.dropped, "the one drawn over");
  Equal(0, second.pending, "nothing pending");
  Equal(first.pending + second.new_frames,
        second.shown + second.dropped + second.pending,
        "the second window adds up with what was pending");
  Equal(2, second.most_per_take, "most per take counts the pending frames");
}

void TheOffsetOfAudioAndVideo() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  counter.AvOffset(0.010);
  counter.AvOffset(-0.030);
  counter.AvOffset(0.005);
  counter.AvOffset(std::nan(""));
  const auto counts = counter.Read(100 * kMs);
  Equal(3, counts.av_samples, "samples (not a number left out)");
  Near(5.0, counts.av_last_ms, 1e-9, "last offset in ms");
  Near(-5.0, counts.av_mean_ms, 1e-9, "mean offset in ms");
  Near(-30.0, counts.av_largest_ms, 1e-9,
       "the offset farthest from zero, with its sign");
  const auto empty = counter.Read(200 * kMs);
  Equal(0, empty.av_samples, "no sample since");
  Near(0.0, empty.av_mean_ms, 1e-9, "no mean without a sample");
}

void TheFlagsOfTheNextFrame() {
  using frame_counter::IsNewFrame;
  Check(!IsNewFrame(0), "no frame");
  Check(IsNewFrame(frame_counter::kInfoPresent), "a frame");
  Check(!IsNewFrame(frame_counter::kInfoPresent | frame_counter::kInfoRedraw),
        "the frame shown drawn again");
  Check(!IsNewFrame(frame_counter::kInfoPresent | frame_counter::kInfoRepeat),
        "a repetition of display sync");
  Check(IsNewFrame(frame_counter::kInfoPresent | (uint64_t{1} << 3)),
        "a frame that blocks for vsync is new");
  Equal(1, static_cast<int64_t>(frame_counter::kInfoPresent), "PRESENT is 1 << 0");
  Equal(2, static_cast<int64_t>(frame_counter::kInfoRedraw), "REDRAW is 1 << 1");
  Equal(4, static_cast<int64_t>(frame_counter::kInfoRepeat), "REPEAT is 1 << 2");
}

// The plugins draw on one thread and Flutter takes on another while Dart
// reads: every new frame is counted once, whichever thread wins
void TheThreadsCountEveryFrameOnce() {
  frame_counter::FrameCounter counter;
  counter.Read(0);
  constexpr int kFrames = 20000;
  std::thread drawer([&]() {
    for (int i = 0; i < kFrames; i++) {
      counter.NewFrame();
    }
  });
  std::thread taker([&]() {
    for (int i = 0; i < kFrames; i++) {
      counter.Taken();
    }
  });
  frame_counter::Counts total;
  for (int i = 0; i < 50; i++) {
    const auto counts = counter.Read((i + 1) * kMs);
    total.new_frames += counts.new_frames;
    total.shown += counts.shown;
    total.dropped += counts.dropped;
    total.takes += counts.takes;
    total.repeated += counts.repeated;
  }
  drawer.join();
  taker.join();
  const auto last = counter.Read(100 * kMs);
  total.new_frames += last.new_frames;
  total.shown += last.shown;
  total.dropped += last.dropped;
  total.takes += last.takes;
  total.repeated += last.repeated;
  Equal(kFrames, total.new_frames, "every new frame counted");
  Equal(kFrames, total.takes, "every take counted");
  Equal(total.takes, total.shown + total.repeated, "each take shown or repeated");
  Equal(total.new_frames, total.shown + total.dropped + last.pending,
        "each new frame shown, dropped or pending");
}

}  // namespace

int main() {
  NothingIsCountedBeforeTheFirstRead();
  OneNewFrameATakeIsShown();
  ATakeWithoutANewFrameIsARepeat();
  FramesDrawnOverBeforeATakeAreDropped();
  AFrameNotYetTakenIsPendingAcrossReads();
  TheOffsetOfAudioAndVideo();
  TheFlagsOfTheNextFrame();
  TheThreadsCountEveryFrameOnce();
  std::printf("%d checks, %d failed\n", checks, failures);
  return failures == 0 ? 0 : 1;
}
