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
echo "TV check: listening: $(adb shell 'ss -ltn 2>/dev/null || netstat -ltn' | grep -E '646[67]|47815' | tr -s ' ' | tr -d '\r' | tr '\n' ';')"
# adb comes from the TV's own loopback address, which the remote service hangs up on. The emulator's
# own forwarding comes in over the network, as a phone does.
answers() { echo | timeout 8 openssl s_client -connect "127.0.0.1:$1" 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; }
if ! answers 6466; then
  adb emu redir add tcp:16466:6466; adb emu redir add tcp:16467:6467
  for PORT in 16467 16466; do answers $PORT && echo "TV check: $PORT answers over the network" || echo "TV check: $PORT doesn't answer over the network"; done
  export REEL_TV_REMOTE_PORT=16466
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
  # What the remote service itself said, first: everything from its process, and its crashes.
  SERVICE=$(adb shell pidof com.google.android.tv.remote.service | tr -d '\r' | awk '{print $1}')
  echo "--- remote service, process ${SERVICE:-none}"
  [ -n "$SERVICE" ] && adb logcat -d --pid="$SERVICE" | tail -120 | cut -c1-300
  echo "--- the rest"
  adb logcat -d | grep -iE "AndroidRuntime|FATAL|ExoPlayer|reel" | tail -80
  exit 1
fi
