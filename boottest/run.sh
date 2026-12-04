#!/usr/bin/env bash
# JuheMusic v3 boot test: install the v6-line mod v3 APK on an ARM64 emulator,
# launch it, screenshot, and capture the crash stack if it dies on startup.
# Runs on macos-15 (Apple Silicon) GitHub runner. Writes everything to out/.
# Never exits non-zero: partial results are more useful than a red X.
set +e
mkdir -p out
START=$SECONDS
el() { echo "$((SECONDS-START))s elapsed"; }
PKG=com.bileizhen.currentmusic.aggregate.v6
EXPECTED_SHA=d744f9096bff50d8a76ab83c17f90bf306d5353c9760a60f3b8ba5443dfecb5b

echo "===== runner info ====="
uname -a
sysctl -n machdep.cpu.brand_string 2>/dev/null
df -h . | tail -1
java -version 2>&1 | head -2

echo "===== install Android SDK (cmdline tools) ====="
SDK=$HOME/android-sdk
mkdir -p "$SDK/cmdline-tools"
curl -sL -o /tmp/cmdtools.zip https://dl.google.com/android/repository/commandlinetools-mac-11076708_latest.zip
unzip -q /tmp/cmdtools.zip -d "$SDK/cmdline-tools"
mv "$SDK/cmdline-tools/cmdline-tools" "$SDK/cmdline-tools/latest"
export ANDROID_HOME=$SDK
export ANDROID_SDK_ROOT=$SDK
export PATH=$SDK/cmdline-tools/latest/bin:$SDK/platform-tools:$SDK/emulator:$PATH
sdkmanager --version
yes | sdkmanager --licenses > /dev/null 2>&1
echo "--- installing packages (platform-tools, emulator, arm64 image api33) ---"
sdkmanager "platform-tools" "emulator" "platforms;android-33" "system-images;android-33;google_apis;arm64-v8a" 2>&1 | tail -5
el

echo "===== create AVD ====="
echo no | avdmanager create avd -n emu33 -k "system-images;android-33;google_apis;arm64-v8a" -d pixel_6 --force 2>&1 | tail -3
if [ ! -d "$HOME/.android/avd/emu33.avd" ]; then
  echo "pixel_6 profile failed, retrying without device profile"
  echo no | avdmanager create avd -n emu33 -k "system-images;android-33;google_apis;arm64-v8a" --force 2>&1 | tail -3
fi
CFG=$HOME/.android/avd/emu33.avd/config.ini
{
  echo "hw.ramSize=2048"
  echo "disk.dataPartition.size=6144M"
  echo "hw.lcd.width=1080"
  echo "hw.lcd.height=1920"
  echo "hw.lcd.density=420"
} >> "$CFG"
grep -E "image.sysdir|hw.ramSize|disk.dataPartition|hw.lcd" "$CFG"
emulator -version 2>&1 | head -2

echo "===== boot emulator (headless) ====="
BOOT_START=$SECONDS
nohup emulator -avd emu33 -port 5554 -no-window -no-audio -no-boot-anim -gpu swiftshader_indirect -memory 2048 -no-snapshot -no-metrics > out/emulator.log 2>&1 &
adb wait-for-device
BOOTED=""
for i in $(seq 1 120); do
  B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  if [ "$B" = "1" ]; then BOOTED=1; break; fi
  sleep 5
done
BOOT_SECS=$((SECONDS-BOOT_START))
echo "boot_completed=${BOOTED:-0} boot_seconds=$BOOT_SECS"
adb shell getprop ro.build.version.sdk
adb shell getprop ro.product.cpu.abi
adb shell input keyevent 82
sleep 3
adb exec-out screencap -p > out/00_home.png

echo "===== reassemble APK from b64 parts ====="
ls -la boottest/parts/ | head -25
cat boottest/parts/part*.b64 | tr -d '\n\r ' | base64 -d > app.apk
ls -la app.apk
APK_SHA=$(shasum -a 256 app.apk | awk '{print $1}')
echo "apk sha256: $APK_SHA (expected $EXPECTED_SHA)"
if [ "$APK_SHA" = "$EXPECTED_SHA" ]; then echo "SHA_MATCH=1"; else echo "SHA_MATCH=0"; fi
el

run_timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }

echo "===== install v3 ($PKG) ====="
run_timeout 600 adb install -r -g app.apk > out/install.txt 2>&1
echo "install exit=$?"
cat out/install.txt
adb shell pm list packages | grep -i bileizhen

echo "===== launch ====="
adb logcat -c
MAIN=$(adb shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER $PKG 2>/dev/null | tail -1 | tr -d '\r')
echo "launcher activity: $MAIN"
if [ -n "$MAIN" ] && [ "$MAIN" != "No activity found" ]; then
  adb shell am start -n "$MAIN" 2>&1 | tail -2
else
  adb shell monkey -p $PKG -c android.intent.category.LAUNCHER 1 2>&1 | tail -2
fi
echo "waiting 10s..."
sleep 10
adb exec-out screencap -p > out/01_after_launch_10s.png
adb shell pidof $PKG > out/pid_10s.txt
echo "pid@10s: $(cat out/pid_10s.txt)"
adb shell dumpsys activity activities 2>/dev/null | grep -E "topResumedActivity|ResumedActivity" | head -3 > out/foreground_10s.txt
cat out/foreground_10s.txt
echo "waiting another 15s (stability)..."
sleep 15
adb exec-out screencap -p > out/02_after_25s.png
adb shell pidof $PKG > out/pid_25s.txt
echo "pid@25s: $(cat out/pid_25s.txt)"

echo "===== logcat ====="
adb logcat -d > out/logcat_full.txt 2>&1
wc -l out/logcat_full.txt
# Extract every FATAL EXCEPTION block (with following stack lines)
awk '/FATAL EXCEPTION/{c=90} c&&c--' out/logcat_full.txt > out/crash_stack.txt
grep -nE "FATAL EXCEPTION|AndroidRuntime|VerifyError|ClassNotFound|NoSuchMethod|NoClassDefFound" out/logcat_full.txt | head -40 > out/crash_index.txt
wc -l out/crash_stack.txt
head -60 out/crash_stack.txt
tail -30 out/emulator.log > out/emulator_tail.txt

echo "===== REPORT.md ====="
PID10=$(cat out/pid_10s.txt | tr -d '\r')
PID25=$(cat out/pid_25s.txt | tr -d '\r')
FATAL_LINES=$(grep -c "FATAL EXCEPTION" out/logcat_full.txt)
if [ "$FATAL_LINES" -gt 0 ]; then VERDICT="CRASHED (FATAL EXCEPTION x$FATAL_LINES)"; elif [ -n "$PID25" ]; then VERDICT="LAUNCH_OK (pid alive at 25s)"; else VERDICT="UNKNOWN (no fatal, no pid at 25s)"; fi
{
  echo "# JuheMusic v3 boot test - report"
  echo
  echo "- verdict: $VERDICT"
  echo "- runner: $(uname -srm), $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "- system image: system-images;android-33;google_apis;arm64-v8a (API 33), AVD RAM 2048MB, LCD 1080x1920"
  echo "- boot_completed: ${BOOTED:-0}, boot_seconds: $BOOT_SECS"
  echo "- device abi: $(adb shell getprop ro.product.cpu.abi | tr -d '\r'), sdk: $(adb shell getprop ro.build.version.sdk | tr -d '\r')"
  echo "- apk bytes: $(stat -f %z app.apk 2>/dev/null), sha256: $APK_SHA, sha_match: $([ "$APK_SHA" = "$EXPECTED_SHA" ] && echo yes || echo NO)"
  echo "- install: $(tail -1 out/install.txt)"
  echo "- launcher activity: $MAIN"
  echo "- pid@10s: $PID10 ; pid@25s: $PID25"
  echo "- foreground@10s: $(cat out/foreground_10s.txt)"
  echo "- FATAL EXCEPTION count: $FATAL_LINES"
  echo "- total elapsed seconds: $((SECONDS-START))"
  echo
  echo "Screenshots: 00_home.png (post-boot), 01_after_launch_10s.png, 02_after_25s.png"
  echo "Crash stack: crash_stack.txt ; full log: logcat_full.txt"
} > out/REPORT.md
cat out/REPORT.md

echo "===== encode screenshots as split base64 (connector readback) ====="
mkdir -p out/b64
for f in out/*.png; do
  b=$(basename "$f")
  base64 < "$f" | split -b 60000 - "out/b64/$b.b64."
done
ls -la out/ out/b64/ | head -40
adb emu kill
echo "DONE"
true
