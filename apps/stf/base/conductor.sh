# Conductor: the adb pod's only process. It runs the shared ADB server that
# STF's provider uses (--allow-remote), and every 10 s makes the emulators
# match the EMULATORS setting (stf-settings, mounted at /settings; ESO
# refreshes it, the kubelet re-projects it):
#  - scales StatefulSet/emulator, whose manifest leaves replicas to this loop;
#  - keeps the server connected to emulator-N.emulator:5555 for N < count,
#    reconnecting any that is not in state "device", and disconnects the rest.
# Server and loop share one container: a separate client container would
# start a rival server of its own whenever the real one was down.
# The ConfigMap is substitute: disabled, so ${...} is safe from Flux.
# Test: bash scripts/test-stf-conductor.sh (SA_DIR/SETTINGS_DIR/INTERVAL/KUBE_API
# exist for it).
set -u
MAX="${MAX_EMULATORS:-6}"
DEFAULT="${DEFAULT_EMULATORS:-3}"
SA="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
SETTINGS="${SETTINGS_DIR:-/settings}"
API="${KUBE_API:-https://kubernetes.default.svc}/apis/apps/v1/namespaces/$(cat "$SA/namespace")/statefulsets/emulator/scale"

adb -a -P 5037 server nodaemon &
server=$!
trap 'kill "$server" 2>/dev/null; exit 0' TERM INT

# The wanted count: a whole number capped at MAX; anything else means DEFAULT.
count() {
  n="$(cat "$SETTINGS/EMULATORS" 2>/dev/null || true)"
  case "$n" in '' | *[!0-9]*) n="$DEFAULT" ;; esac
  [ "$n" -gt "$MAX" ] && n="$MAX"
  echo "$n"
}

scale() {
  wget -q -O /dev/null --method=PATCH \
    --header="Authorization: Bearer $(cat "$SA/token")" \
    --header="Content-Type: application/merge-patch+json" \
    --ca-certificate="$SA/ca.crt" \
    --body-data="{\"spec\":{\"replicas\":$1}}" "$API"
}

scaled=
while kill -0 "$server" 2>/dev/null; do
  want="$(count)"
  if [ "$want" != "$scaled" ] && scale "$want"; then
    echo "emulators: scaled to $want"
    scaled="$want"
  fi
  devices="$(adb devices 2>/dev/null | tail -n +2)"
  i=0
  while [ "$i" -lt "$want" ]; do
    host="emulator-$i.emulator:5555"
    if ! printf '%s\n' "$devices" | grep -qxF "$(printf '%s\tdevice' "$host")"; then
      adb disconnect "$host" >/dev/null 2>&1
      out="$(adb connect "$host" 2>&1)"
      case "$out" in *"connected to"*) echo "emulators: $out" ;; esac
    fi
    i=$((i + 1))
  done
  printf '%s\n' "$devices" | sed -n 's/^\(emulator-\([0-9][0-9]*\)\.emulator:5555\)[[:space:]].*/\2 \1/p' |
    while read -r n host; do
      if [ "$n" -ge "$want" ]; then
        adb disconnect "$host" >/dev/null 2>&1 && echo "emulators: disconnected $host"
      fi
    done
  sleep "${INTERVAL:-10}"
done
echo "adb server exited" >&2
exit 1
