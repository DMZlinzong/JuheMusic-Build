#!/usr/bin/env bash
# ARM64 emulator feasibility trial: F99 car build v35 + HUD simulator app v7.
# Runs on macos-14 (Apple Silicon) GitHub runner. Writes everything to out/.
# Never exits non-zero: partial results are more useful than a red X.
set +e
mkdir -p out
START=$SECONDS
el() { echo "$((SECONDS-START))s elapsed"; }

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
  echo "hw.lcd.width=1280"
  echo "hw.lcd.height=720"
  echo "hw.lcd.density=160"
} >> "$CFG"
grep -E "image.sysdir|hw.ramSize|disk.dataPartition|hw.lcd" "$CFG"
emulator -version 2>&1 | head -2

echo "===== boot emulator (headless) ====="
BOOT_START=$SECONDS
nohup emulator -avd emu33 -port 5554 -no-window -no-audio -no-boot-anim -gpu swiftshader_indirect -memory 2048 -no-snapshot -no-metrics > out/emulator.log 2>&1 &
adb wait-for-device
BOOTED=""
for i in $(seq 1 180); do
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
ls -la out/

echo "===== download APKs from Drive ====="
python3 -m pip install -q --user gdown 2>&1 | tail -1
export PATH=$HOME/Library/Python/3.*/bin:$HOME/.local/bin:$PATH
gdown "https://drive.google.com/uc?id=17H1Qyku8t0Q4D68eVPyqVaUsUO_XKWY7" -O f99.apk 2>&1 | tail -2
if [ ! -s f99.apk ]; then
  echo "gdown failed for f99, trying curl confirm flow"
  curl -sL "https://drive.google.com/uc?export=download&id=17H1Qyku8t0Q4D68eVPyqVaUsUO_XKWY7&confirm=t" -o f99.apk
fi
gdown "https://drive.google.com/uc?id=1Hpa0yh-_slI05nD3NJa7gwQuj_HWkN9W" -O sim.apk 2>&1 | tail -2
if [ ! -s sim.apk ]; then
  echo "gdown failed for sim, trying curl confirm flow"
  curl -sL "https://drive.google.com/uc?export=download&id=1Hpa0yh-_slI05nD3NJa7gwQuj_HWkN9W&confirm=t" -o sim.apk
fi
ls -la f99.apk sim.apk
echo "expected: f99=294670473 sim=63933"
el

run_timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }

echo "===== install + launch F99 (com.autonavi.minimap) ====="
run_timeout 900 adb install -r -g f99.apk > out/install_f99.txt 2>&1
echo "install exit=$?"
cat out/install_f99.txt
adb logcat -c
MAIN=$(adb shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER com.autonavi.minimap 2>/dev/null | tail -1 | tr -d '\r')
echo "launcher activity: $MAIN"
if [ -n "$MAIN" ] && [ "$MAIN" != "No activity found" ]; then
  adb shell am start -n "$MAIN" 2>&1 | tail -2
else
  adb shell monkey -p com.autonavi.minimap -c android.intent.category.LAUNCHER 1 2>&1 | tail -2
fi
echo "waiting 80s..."
sleep 80
adb exec-out screencap -p > out/01_amap_80s.png
adb shell dumpsys activity activities 2>/dev/null | grep -E "topResumedActivity|ResumedActivity" | head -3 > out/foreground_amap.txt
cat out/foreground_amap.txt
echo "waiting another 60s (stability)..."
sleep 60
adb exec-out screencap -p > out/02_amap_140s.png
adb shell pidof com.autonavi.minimap > out/amap_pid.txt
echo "amap pid: $(cat out/amap_pid.txt)"

echo "===== install + launch HUD simulator (cn.hud.simulator) ====="
run_timeout 300 adb install -r -g sim.apk > out/install_sim.txt 2>&1
echo "install exit=$?"
cat out/install_sim.txt
SIMMAIN=$(adb shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER cn.hud.simulator 2>/dev/null | tail -1 | tr -d '\r')
echo "sim launcher activity: $SIMMAIN"
if [ -n "$SIMMAIN" ] && [ "$SIMMAIN" != "No activity found" ]; then
  adb shell am start -n "$SIMMAIN" 2>&1 | tail -2
else
  adb shell monkey -p cn.hud.simulator -c android.intent.category.LAUNCHER 1 2>&1 | tail -2
fi
sleep 15
adb exec-out screencap -p > out/03_sim.png
adb shell pidof cn.hud.simulator > out/sim_pid.txt
echo "sim pid: $(cat out/sim_pid.txt)"

echo "===== logcat ====="
adb logcat -d > out/logcat_full.txt 2>&1
tail -400 out/logcat_full.txt > out/logcat_tail.txt
grep -nE "FATAL EXCEPTION|VerifyError|UnsatisfiedLinkError|AndroidRuntime|amap|autonavi" out/logcat_full.txt | tail -60 > out/crashes.txt
wc -l out/logcat_full.txt out/crashes.txt
tail -30 out/emulator.log > out/emulator_tail.txt

echo "===== REPORT.md ====="
{
  echo "# Emulator feasibility trial - report"
  echo
  echo "- runner: $(uname -srm), $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "- system image: system-images;android-33;google_apis;arm64-v8a (API 33), AVD RAM 2048MB, LCD 1280x720"
  echo "- boot_completed: ${BOOTED:-0}, boot_seconds: $BOOT_SECS"
  echo "- device abi: $(adb shell getprop ro.product.cpu.abi | tr -d '\r'), sdk: $(adb shell getprop ro.build.version.sdk | tr -d '\r')"
  echo "- f99.apk bytes: $(stat -f %z f99.apk 2>/dev/null) (expected 294670473)"
  echo "- sim.apk bytes: $(stat -f %z sim.apk 2>/dev/null) (expected 63933)"
  echo "- install f99: $(tail -1 out/install_f99.txt)"
  echo "- install sim: $(tail -1 out/install_sim.txt)"
  echo "- amap launcher: $MAIN ; pid after 140s: $(cat out/amap_pid.txt)"
  echo "- amap foreground: $(cat out/foreground_amap.txt)"
  echo "- sim launcher: $SIMMAIN ; pid: $(cat out/sim_pid.txt)"
  echo "- crash grep lines: $(wc -l < out/crashes.txt)"
  echo "- total elapsed seconds: $((SECONDS-START))"
  echo
  echo "Screenshots: 00_home.png (post-boot), 01_amap_80s.png, 02_amap_140s.png, 03_sim.png"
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
exit 0
