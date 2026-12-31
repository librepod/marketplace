# Runs in the emulator container, right before start-emulator.sh (emulator.yaml):
# on every start, which an init container is not. The image's start-emulator.sh
# reuses any AVD that avdmanager lists, even a broken one, so this script:
#  - removes an AVD whose system image is not in this image (a tag or digest
#    bump moved to another API level or ABI) or that was never fully created
#    (pod killed during avdmanager create), so start-emulator.sh makes a new one;
#  - removes the locks an emulator killed mid-run leaves behind. One of them
#    holds its PID, and the next start refuses the "running" device whenever that
#    PID is live again in the restarted container.
# The ConfigMap is substitute: disabled, so ${...} is safe from Flux.
# Test: bash scripts/test-stf-prepare-avd.sh
set -eu
home="${ANDROID_AVD_HOME:-/data}"
avd="$home/android.avd"

if [ -e "$avd" ] || [ -e "$home/android.ini" ]; then
  sysdir="$(sed -n 's/^image\.sysdir\.1 *= *//p' "$avd/config.ini" 2>/dev/null || true)"
  if [ -z "$sysdir" ] || [ ! -d "$ANDROID_SDK_ROOT/$sysdir" ]; then
    echo "avd: system image '$sysdir' is not in this image; recreating the device"
    rm -rf "$avd" "$home/android.ini"
  fi
fi

rm -rf "$avd"/*.lock "$avd"/*.lock.*
