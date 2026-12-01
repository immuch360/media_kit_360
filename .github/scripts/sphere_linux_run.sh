#!/usr/bin/env bash
# Plays two equirectangular clips in the Linux build of the example on a virtual screen and takes screenshots of the
# view turned by known angles, with the arrow keys (15 degrees a press) and with a mouse drag (renderer C on Linux,
# IMMUCH360-NOTE.md of media_kit_video, patch 19). sphere_linux_check.py then checks the pictures.
#
# The clips:
# - directions.mkv: made here, its colour is its own direction (red the longitude, green the latitude), lossless PNG
#   frames, 5 a second; made for this check, it is CC0 like the rest of this repository's test data;
# - lakeside.mp4: the CC0 panorama "Lakeside" by Greg Zaal (Poly Haven, https://polyhaven.com/a/lakeside, licence
#   https://polyhaven.com/license), checked by its SHA-256, made a 4096 x 2048 H.264 clip, 5 frames a second.
#
# Usage: sphere_linux_run.sh <bundle folder> <output folder>. Needs Xvfb, xdotool, ffmpeg, curl. Writes into the
# output folder the screenshots, the app's logs and shots.txt (one line per screenshot: clip, file, the view the app
# printed, the window's and the video's areas).
set -euo pipefail

bundle=$(realpath "$1")
out=$(realpath -m "$2")
mkdir -p "$out"
cd "$out"

lakeside_url='https://dl.polyhaven.org/file/ph-assets/HDRIs/extra/Tonemapped%20JPG/lakeside.jpg'
lakeside_sha256='ffb773b487144ce62837204baa5ed9f5db62b48cd63fa446bab8fbf43c150e38'

echo "== the clips"
ffmpeg -v error -y -f lavfi \
  -i "nullsrc=s=2048x1024:r=5,format=gbrp,geq=r='255*(X+0.5)/W':g='255*(1-(Y+0.5)/H)':b='128'" \
  -t 120 -c:v png -pix_fmt rgb24 directions.mkv
curl -fsSL --retry 3 -o lakeside.jpg "$lakeside_url"
echo "$lakeside_sha256  lakeside.jpg" | sha256sum -c -
ffmpeg -v error -y -loop 1 -framerate 5 -i lakeside.jpg -t 120 -vf scale=4096:2048 -c:v libx264 -preset veryfast \
  -crf 20 -pix_fmt yuv420p lakeside.mp4
ls -la directions.mkv lakeside.mp4

display_number=99
export DISPLAY=":$display_number"
Xvfb "$DISPLAY" -screen 0 1280x800x24 -nolisten tcp &
xvfb_pid=$!
trap 'kill "$xvfb_pid" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do
  xdpyinfo >/dev/null 2>&1 && break
  sleep 0.2
done
# Mesa's software renderer, as a computer without a graphics card has it
export LIBGL_ALWAYS_SOFTWARE=1
export GDK_BACKEND=x11
# No accessibility bus here: without this GTK waits 25 s for it at the start
export NO_AT_BRIDGE=1

: > shots.txt

# The last line of the app's log ($1) holding the prefix $2, from after it; empty when there is none
last_line() {
  { grep -a "media_kit_360 example: $2" "$1" || true; } | tail -n 1 | sed "s/^.*media_kit_360 example: $2//"
}

shoot() {
  local clip=$1 name=$2 log=$3
  sleep 4
  local file="$clip-$name.png"
  ffmpeg -v error -y -f x11grab -video_size 1280x800 -i "$DISPLAY" -frames:v 1 "$file"
  local view area geometry
  view=$(last_line "$log" 'view: ')
  area=$(last_line "$log" 'video area: ')
  geometry=$(xdotool getwindowgeometry --shell "$window" | grep -E '^(X|Y|WIDTH|HEIGHT)=' | tr '\n' ' ')
  echo "$clip $file view [$view] area [$area] window [$geometry]" | tee -a shots.txt
}

play() {
  local clip=$1 media=$2
  local log="$clip-app.log"
  "$bundle/media_kit_360_example" "$out/$media" > "$log" 2>&1 &
  local app_pid=$!
  window=''
  # Flutter starts slowly on Mesa's software renderer (its shaders compiled by the processor)
  for _ in $(seq 1 600); do
    window=$(xdotool search --onlyvisible --class 'media_kit_360' 2>/dev/null | head -n 1 || true)
    [ -n "$window" ] && grep -aq 'media_kit_360 example: video area' "$log" && break
    sleep 0.3
  done
  if [ -z "$window" ]; then
    echo "::error::the example's window did not show"
    cat "$log"
    kill "$app_pid" || true
    return 1
  fi
  # The first frames, and the renderer probe's first verdict
  sleep 8
  grep -a 'media_kit_360 example: status' "$log" || true
  grep -a 'media_kit: VideoOutput' "$log" || true
  # The middle of the video: the pointer there gives the window the keyboard (no window manager here) and a click
  # gives the view the focus
  read -r ax ay aw ah <<< "$(last_line "$log" 'video area: ')"
  eval "$(xdotool getwindowgeometry --shell "$window")"
  local cx=$((X + ax + aw / 2)) cy=$((Y + ay + ah / 2))
  # Off the picture but in the window, below the video, for the screenshots
  local px=$((X + 4)) py=$((Y + ay + ah + 8))
  xdotool mousemove "$cx" "$cy" click 1 mousemove "$px" "$py"
  shoot "$clip" 0-ahead "$log"
  xdotool key Right Right
  shoot "$clip" 1-right-30 "$log"
  xdotool key Up Up
  shoot "$clip" 2-right-30-up-30 "$log"
  xdotool key Down Down Left Left Left Left Left Left
  shoot "$clip" 3-left-60 "$log"
  # A drag to the left and down: the picture follows the pointer
  xdotool mousemove "$cx" "$cy" mousedown 1
  for _ in $(seq 1 30); do
    xdotool mousemove_relative -- -8 3
    sleep 0.03
  done
  xdotool mouseup 1 mousemove "$px" "$py"
  shoot "$clip" 4-drag "$log"
  kill "$app_pid" || true
  wait "$app_pid" 2>/dev/null || true
}

play directions directions.mkv
play lakeside lakeside.mp4
echo "== shots"
cat shots.txt
