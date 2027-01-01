#!/usr/bin/env bash
# Plays on a running Android TV emulator from a phone's side: TVEndToEndTests is the phone, the app
# on the emulator is the TV. Run after screenshots.sh, which installs the app.
#
#   android/tools/cast-check.sh shots [one test's name]
set -u
OUT=$(mkdir -p "$1" && cd "$1" && pwd)
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
# Three minutes of a test picture with two audio tracks and subtitles.
printf '1\n00:00:01,000 --> 00:02:50,000\nSubtitle from the phone\n' > "$WORK/sub.srt"
ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=1280x720:rate=24 -f lavfi -i sine=440 -f lavfi -i sine=660 -i "$WORK/sub.srt" -t 180 \
  -map 0 -map 1 -map 2 -map 3 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -b:v 1500k -g 48 -c:a aac -c:s srt \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=jpn -metadata:s:s:0 language=eng "$WORK/video.mkv" || { echo "::error::couldn't make the video"; exit 1; }
ls -lh "$WORK/video.mkv"
for PORT in 47815 6466 6467; do adb forward tcp:$PORT tcp:$PORT; done
adb shell am force-stop community.reel.app
adb logcat -c
# Not in mock mode, which would answer for the video's server too; ReelShot keeps first-run setup away.
adb shell am start -n community.reel.app/.MainActivity --es ReelShot home >/dev/null
echo "TV check: remote service on this image: $(adb shell pm list packages | grep -iE 'tv.remote|remote.service' | tr -d '\r' | tr '\n' ' ')"
sleep 12
# adb reaches the TV's loopback address only. The remote service may listen on the network's address
# instead, as it has to on a real TV, so a small relay on the TV passes the connection on.
echo "TV check: listening: $(adb shell 'ss -ltn 2>/dev/null || netstat -ltn' | grep -E '646[67]|47815' | tr -s ' ' | tr -d '\r' | tr '\n' ';')"
echo "TV check: addresses: $(adb shell ip -4 -o addr | awk '{print $2, $4}' | tr '\n' ';')"
if [ -z "$(echo | timeout 8 openssl s_client -connect 127.0.0.1:6466 2>/dev/null | grep 'BEGIN CERTIFICATE')" ]; then
  for IP in $(adb shell ip -4 -o addr | awk '{print $4}' | cut -d/ -f1 | grep -v '^127'); do
    adb forward tcp:16466 tcp:16466
    adb shell "nohup toybox nc -s 127.0.0.1 -p 16466 -L toybox nc $IP 6466 >/dev/null 2>&1 &"
    sleep 1
    if echo | timeout 8 openssl s_client -connect 127.0.0.1:16466 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; then
      echo "TV check: the remote service answers on $IP"
      export REEL_TV_REMOTE_PORT=16466
      break
    fi
    echo "TV check: no answer on $IP"
    adb shell pkill -f 16466
  done
fi
# What the TV's remote service asks a phone for, if it's there.
for PORT in 6467 ${REEL_TV_REMOTE_PORT:-6466}; do
  echo "TV check: port $PORT: $(echo | timeout 8 openssl s_client -connect 127.0.0.1:$PORT 2>&1 | grep -E 'Protocol|Acceptable|^CN|CN ?=|No client|alert|errno' | head -8 | tr '\n' ';')"
done
REEL_TV_VIDEO="$WORK/video.mkv" REEL_TV_SHOTS="$OUT" timeout 900 ./gradlew :core:test --tests "*TVEndToEndTests.${2:-*}" -i 2>&1 | tee "$WORK/check.log" | grep -E "TV check|TVEndToEndTests|AssertionError|BUILD|Exception|Caused by|^\s+at community"
STATUS=${PIPESTATUS[0]}
for SHOT in "$OUT"/tv-cast-*.png; do
  [ -s "$SHOT" ] || continue
  python3 - "$SHOT" "${SHOT%.png}-small.jpg" <<'PY' && { echo "=== SHOT $(basename "${SHOT%.png}") ==="; base64 -w0 "${SHOT%.png}-small.jpg"; echo; echo "=== END SHOT ==="; }
import sys
from PIL import Image
image = Image.open(sys.argv[1]).convert("RGB")
image.thumbnail((480, 480))
image.save(sys.argv[2], quality=55)
PY
done
if [ "$STATUS" != 0 ]; then
  echo "::error::Playing on the TV from a phone failed"
  adb logcat -d | grep -iE "AndroidRuntime|FATAL|ExoPlayer|reel" | tail -80
  exit 1
fi
