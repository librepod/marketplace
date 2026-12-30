#!/usr/bin/env bash
# Tests apps/stf/base/conductor.sh against stub adb and wget: it scales the
# emulator StatefulSet to the EMULATORS setting (default 1, capped at 6) on
# every pass, connects emulator-N.emulator:5555 for N < count, reconnects one
# stuck outside "device" only after RECONNECT_AFTER passes, and disconnects
# the rest. The stub server "listens" via a fake PROC_NET.
# Usage: bash scripts/test-stf-conductor.sh   (SH=dash runs it under the image's shell)
set -euo pipefail
cd "$(dirname "$0")/.."

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; echo "--- calls" >&2; cat "$T/calls" >&2 || true; exit 1; }

mkdir -p "$T/bin" "$T/sa" "$T/settings" "$T/net"
echo '   0: 00000000:13AD 00000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 1' >"$T/net/tcp"
echo stf >"$T/sa/namespace"; echo token >"$T/sa/token"; : >"$T/sa/ca.crt"
: >"$T/devices"

# adb: "server" idles like the real one; devices/connect/disconnect keep a
# serial<TAB>state table in $T/devices.
cat >"$T/bin/adb" <<STUB
#!/usr/bin/env bash
D="$T/devices"
echo "adb \$*" >>"$T/calls"
case "\$1" in
  -a) exec sleep 600 ;;
  devices) echo "List of devices attached"; cat "\$D" ;;
  connect) grep -v "^\$2	" "\$D" >"\$D.n" || true; printf '%s\tdevice\n' "\$2" >>"\$D.n"; mv "\$D.n" "\$D"; echo "connected to \$2" ;;
  disconnect) grep -v "^\$2	" "\$D" >"\$D.n" || true; mv "\$D.n" "\$D" ;;
esac
STUB
cat >"$T/bin/wget" <<STUB
#!/usr/bin/env bash
echo "wget \$*" >>"$T/calls"
STUB
chmod +x "$T/bin/adb" "$T/bin/wget"

# run <EMULATORS or "-" for none>: one short conductor run (~6 passes), then stop it.
run() {
  : >"$T/calls"
  if [ "$1" = - ]; then rm -f "$T/settings/EMULATORS"; else echo "$1" >"$T/settings/EMULATORS"; fi
  PATH="$T/bin:$PATH" SA_DIR="$T/sa" SETTINGS_DIR="$T/settings" INTERVAL=0.2 KUBE_API=https://api \
    PROC_NET="${PROC_NET:-$T/net}" RECONNECT_AFTER="${RECONNECT_AFTER:-3}" \
    MAX_EMULATORS=6 DEFAULT_EMULATORS=1 "${SH:-sh}" apps/stf/base/conductor.sh >"$T/out" 2>&1 &
  local pid=$!
  sleep 1.2
  kill -TERM "$pid"; wait "$pid" || fail "conductor exited non-zero on TERM"
}
scaled_to() { grep -q -- "--body-data={\"spec\":{\"replicas\":$1}} https://api/apis/apps/v1/namespaces/stf/statefulsets/emulator/scale" "$T/calls" || fail "not scaled to $1"; }
held() { [ "$(cut -f1 "$T/devices" | sort | tr '\n' ' ')" = "$1" ] || fail "devices '$(cut -f1 "$T/devices" | sort | tr '\n' ' ')', want '$1'"; }

run 3
scaled_to 3
held "emulator-0.emulator:5555 emulator-1.emulator:5555 emulator-2.emulator:5555 "
[ "$(grep -c '^wget' "$T/calls")" -gt 1 ] || fail "scaled only once: drift would never be undone"
grep -- '--timeout=10 --tries=1' "$T/calls" >/dev/null || fail "wget can hang the loop"
[ "$(grep -c 'scaled to 3' "$T/out")" = 1 ] || fail "logs every pass, not on change"
echo "ok scales every pass, connects to the setting"

printf 'emulator-1.emulator:5555\toffline\n' >"$T/devices.o"
grep -v '^emulator-1\.' "$T/devices" >>"$T/devices.o"; mv "$T/devices.o" "$T/devices"
run 3
grep -q 'adb disconnect emulator-1.emulator:5555' "$T/calls" || fail "offline emulator-1 not reconnected"
grep -q "emulator-1.emulator:5555	device" "$T/devices" || fail "emulator-1 not back to device"
echo "ok reconnects a device stuck outside \"device\""

printf 'emulator-1.emulator:5555\toffline\n' >"$T/devices.o"
grep -v '^emulator-1\.' "$T/devices" >>"$T/devices.o"; mv "$T/devices.o" "$T/devices"
RECONNECT_AFTER=100 run 3
grep -q 'adb disconnect emulator-1' "$T/calls" && fail "booting (offline) emulator-1 reconnected too early"
grep -q 'adb connect emulator-1' "$T/calls" && fail "booting (offline) emulator-1 reconnected too early"
echo "ok leaves a booting (offline) device alone"

run 1
scaled_to 1
held "emulator-0.emulator:5555 "
echo "ok shrinking disconnects the surplus"

run 0
scaled_to 0
held ""
echo "ok 0 turns them all off"

run 9;   scaled_to 6; echo "ok caps at MAX_EMULATORS"
run abc; scaled_to 1; echo "ok garbage means the default"
run -;   scaled_to 1; echo "ok a missing key means the default"

mkdir -p "$T/nonet"
PROC_NET="$T/nonet" run 1
grep -qv '^adb -a' "$T/calls" && fail "adb client ran before the server listened"
echo "ok waits for the server to listen"
echo PASS
