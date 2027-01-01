#!/usr/bin/env bash
# Tests apps/stf/base/prepare-avd.sh on a fixture AVD home: it keeps a device
# whose system image exists (dropping only its locks), and removes one whose
# system image is gone, whose config.ini is missing, or that is only an orphan
# android.ini, so start-emulator.sh recreates it; and that the emulator container
# runs it itself, that STF does not reset an emulator between uses, and that the
# emulator does not render with SwiftShader.
# Usage: bash scripts/test-stf-prepare-avd.sh   (SH=dash runs it under the image's shell)
set -euo pipefail
cd "$(dirname "$0")/.."

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export ANDROID_SDK_ROOT="$T/sdk" ANDROID_AVD_HOME="$T/data"
mkdir -p "$ANDROID_SDK_ROOT/system-images/android-33/google_apis/x86_64"

# avd <sysdir or "-" for no config.ini>: a fresh AVD home holding one device.
avd() {
  rm -rf "$ANDROID_AVD_HOME"; mkdir -p "$ANDROID_AVD_HOME/android.avd"
  echo "path=$ANDROID_AVD_HOME/android.avd" >"$ANDROID_AVD_HOME/android.ini"
  echo data >"$ANDROID_AVD_HOME/android.avd/userdata-qemu.img"
  [ "$1" = - ] || printf 'hw.cpu.arch=x86_64\nimage.sysdir.1=%s\n' "$1" >"$ANDROID_AVD_HOME/android.avd/config.ini"
}
run() { "${SH:-sh}" apps/stf/base/prepare-avd.sh >/dev/null; }

# A usable device survives; only its locks go.
avd system-images/android-33/google_apis/x86_64/
touch "$ANDROID_AVD_HOME/android.avd/hardware-qemu.ini.lock" "$ANDROID_AVD_HOME/android.avd/multiinstance.lock.1"
run
[ -f "$ANDROID_AVD_HOME/android.avd/userdata-qemu.img" ] || fail "usable device was removed"
[ -f "$ANDROID_AVD_HOME/android.ini" ] || fail "usable device's android.ini was removed"
! ls "$ANDROID_AVD_HOME"/android.avd/*.lock* >/dev/null 2>&1 || fail "locks were kept"

# The image moved to another system image: the device goes.
avd system-images/android-34/google_apis/x86_64/
run
[ ! -e "$ANDROID_AVD_HOME/android.avd" ] && [ ! -e "$ANDROID_AVD_HOME/android.ini" ] || fail "device on a missing system image was kept"

# A half-created device (no config.ini) goes.
avd -
run
[ ! -e "$ANDROID_AVD_HOME/android.avd" ] && [ ! -e "$ANDROID_AVD_HOME/android.ini" ] || fail "device without config.ini was kept"

# An orphan android.ini goes.
rm -rf "$ANDROID_AVD_HOME"; mkdir -p "$ANDROID_AVD_HOME"; : >"$ANDROID_AVD_HOME/android.ini"
run
[ ! -e "$ANDROID_AVD_HOME/android.ini" ] || fail "orphan android.ini was kept"

# A first start (empty volume) is a no-op.
rm -rf "$ANDROID_AVD_HOME"; mkdir -p "$ANDROID_AVD_HOME"
run || fail "empty AVD home failed"

# The emulator container runs it first, so on every start and not once per pod.
E=apps/stf/base/emulator.yaml P=apps/stf/overlays/librepod/patch-helmrelease.yaml
! grep -q initContainers "$E" || fail "prepare-avd is an init container: it would not run before a restarted emulator"
grep -q 'command:.*prepare-avd.sh && exec /opt/start-emulator.sh' "$E" || fail "the emulator container does not run prepare-avd.sh before start-emulator.sh"
grep -q 'extraArgs:.*--no-cleanup' "$P" || fail "the emulator provider cleans up: add --no-cleanup to its extraArgs ($P)"

# The emulator does not render with SwiftShader, which crashed it under a heavy UI.
grep -q 'name: GPU_ACCELERATED, value: "true"' "$E" || fail "the emulator renders with SwiftShader: set GPU_ACCELERATED=true ($E)"

echo "PASS: stf emulator"
