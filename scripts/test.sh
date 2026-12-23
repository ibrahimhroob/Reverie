#!/bin/zsh
# Generates test media and runs every test. Needs ffmpeg (brew install ffmpeg).
#   scripts/test.sh                 all tests
#   scripts/test.sh PlayerTests     one suite or test
#   REVERIE_LIVE=1 scripts/test.sh LiveTests   real requests with the accounts signed in on this Mac
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=${REVERIE_TEST_DIR:-${TMPDIR:-/tmp}/reverie-tests}
M="$WORK/media"; mkdir -p "$M" "$WORK/support"
export REVERIE_TEST_MEDIA="$M" REVERIE_CACHE_DIR="$WORK/cache" REVERIE_SUPPORT_DIR="$WORK/support"

make() { [[ -s "$M/$1" ]] && return; local out="$M/$1"; shift; ffmpeg -v error -y "$@" "$out"; }
# A 12-bit frame number is drawn as black and white squares across the top, so tests can tell exactly which frame they see.
BARCODE="drawbox=x=0:y=0:w=iw:h=64:color=black:t=fill"
for i in {0..11}; do BARCODE+=",drawbox=x=$((i * 64)):y=0:w=64:h=64:color=white:t=fill:enable='eq(mod(floor(n/$((2 ** i))),2),1)'"; done
enc=(-c:v hevc_videotoolbox -tag:v hvc1 -pix_fmt yuv420p -color_primaries bt709 -color_trc bt709 -colorspace bt709)

make a30.mp4 -f lavfi -i "testsrc=s=1920x1080:r=30:d=12" -f lavfi -i "sine=f=440:r=48000:d=12" -vf "$BARCODE" $enc -b:v 20M -c:a aac -b:a 192k
make b30.mp4 -f lavfi -i "mandelbrot=s=1920x1080:r=30" -t 8 -vf "$BARCODE" $enc -b:v 20M
make k4.mp4 -f lavfi -i "testsrc=s=3840x2160:r=60:d=10" -f lavfi -i "sine=f=330:r=48000:d=10" -vf "$BARCODE" $enc -b:v 60M -c:a aac
make green.mp4 -f lavfi -i "color=0x00d933:s=1280x720:r=30:d=4" -vf "drawbox=x=480:y=200:w=320:h=320:color=0xd04020:t=fill" $enc -b:v 10M
# iPhone-style HDR: a flat patch that must keep one colour from the first frame to the last.
make hlg.mp4 -f lavfi -i "color=0x90a060:s=1920x1080:r=30:d=3" -vf "scale=out_color_matrix=bt2020:out_range=tv,format=p010le,setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc" -c:v hevc_videotoolbox -profile:v main10 -tag:v hvc1 -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc -b:v 20M
make still.png -f lavfi -i "gradients=s=1200x1600:c0=orange:c1=purple:d=1" -frames:v 1
make detail.mp4 -f lavfi -i "mandelbrot=s=1920x1080:r=60" -t 4 $enc -b:v 40M
make beat.m4a -f lavfi -i "aevalsrc='0.8*sin(2*PI*60*t)*exp(-12*mod(t,0.5))+0.3*(random(0)*2-1)*exp(-60*mod(t,0.5))':s=48000:d=20" -c:a aac -b:a 192k
if [[ ! -s "$M/voice.wav" ]]; then
  say -o "$M/v.aiff" "Welcome to the show. [[slnc 1500]] Today, um, we are testing a brand new video editor. [[slnc 1800]] It runs entirely on Apple Silicon, and it is very fast."
  ffmpeg -v error -y -i "$M/v.aiff" -ar 48000 -ac 1 "$M/voice.wav"
fi
make det.png -i "$M/detail.mp4" -frames:v 1
make shaky.mp4 -loop 1 -i "$M/det.png" -t 4 -r 30 -vf "scale=2200:-2,crop=1280:720:x='300+14*sin(n*1.3)+9*sin(n*2.9)':y='200+12*cos(n*1.7)+7*sin(n*3.1)'" -c:v libx264 -pix_fmt yuv420p -crf 14
make mover.mp4 -f lavfi -i "color=0x20242c:s=1920x1080:r=30:d=5" -f lavfi -i "color=0xffb040:s=260x260:r=30:d=5,format=rgba,geq=r='r(X,Y)':g='g(X,Y)':b='b(X,Y)':a='if(lt(hypot(X-130,Y-130),128),255,0)'" -filter_complex "[0][1]overlay=x='200+260*t':y=400" -c:v libx264 -pix_fmt yuv420p
make vp9.webm -i "$M/a30.mp4" -t 2 -s 640x360 -c:v libvpx-vp9 -deadline realtime -c:a libopus
make x.mkv -i "$M/a30.mp4" -t 2 -c copy
make tone.mp3 -i "$M/voice.wav" -b:a 128k

if (( $# )); then exec swift test --filter "$1"; fi
swift build --build-tests
# Player and interface tests check timing, so each group gets the machine to itself.
fail=0
for g in "EditTests|AnalysisTests|AITests|AccountTests|SmartEditTests|SoundTests" "EngineTests|RenderTests" "PlayerTests|PlayStartTests" "ReverieAppTests"; do swift test --skip-build --filter "$g" || fail=1; done
exit $fail
