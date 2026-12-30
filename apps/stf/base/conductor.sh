# Conductor: the adb pod's only process. It runs the shared ADB server that
# STF's provider uses (--allow-remote), and every 10 s makes the emulators
# match the EMULATORS setting (stf-settings, mounted at /settings; ESO
# refreshes it, the kubelet re-projects it):
#  - scales StatefulSet/emulator, whose manifest leaves replicas to this loop,
#    on every pass, so a recreate or a manual scale is undone;
#  - keeps the server connected to emulator-N.emulator:5555 for N < count:
#    connects any that is missing, reconnects one stuck outside state "device"
#    for RECONNECT_AFTER passes (a booting emulator is "offline" for minutes),
#    and disconnects the rest.
# Server and loop share one container: a separate client container would
# start a rival server of its own whenever the real one was down.
# The ConfigMap is substitute: disabled, so ${...} is safe from Flux.
# Test: bash scripts/test-stf-conductor.sh (SA_DIR/SETTINGS_DIR/INTERVAL/KUBE_API/
# PROC_NET/RECONNECT_AFTER exist for it).
set -u
MAX="${MAX_EMULATORS:-6}"
DEFAULT="${DEFAULT_EMULATORS:-1}"
STALE="${RECONNECT_AFTER:-30}"
SA="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
SETTINGS="${SETTINGS_DIR:-/settings}"
API="${KUBE_API:-https://kubernetes.default.svc}/apis/apps/v1/namespaces/$(cat "$SA/namespace")/statefulsets/emulator/scale"

adb -a -P 5037 server nodaemon &
server=$!
trap 'kill "$server" 2>/dev/null; exit 0' TERM INT

# Any adb client call before the server listens would start a rival,
# localhost-only daemon on 5037 and the real one would exit. 13AD = 5037, 0A = LISTEN.
listening() { grep -qE ':13AD [0-9A-F]+:0000 0A ' "${PROC_NET:-/proc/net}"/tcp "${PROC_NET:-/proc/net}"/tcp6 2>/dev/null; }
while kill -0 "$server" 2>/dev/null && ! listening; do sleep 0.2; done

# The wanted count: a whole number capped at MAX; anything else means DEFAULT.
count() {
  n="$(cat "$SETTINGS/EMULATORS" 2>/dev/null || true)"
  case "$n" in '' | *[!0-9]*) n="$DEFAULT" ;; esac
  [ "$n" -gt "$MAX" ] && n="$MAX"
  echo "$n"
}

scale() {
  wget -q -O /dev/null --timeout=10 --tries=1 --method=PATCH \
    --header="Authorization: Bearer $(cat "$SA/token")" \
    --header="Content-Type: application/merge-patch+json" \
    --ca-certificate="$SA/ca.crt" \
    --body-data="{\"spec\":{\"replicas\":$1}}" "$API"
}

connect() {
  out="$(adb connect "$1" 2>&1)"
  case "$out" in *"connected to"*) echo "emulators: $out" ;; esac
}

scaled=
while kill -0 "$server" 2>/dev/null; do
  want="$(count)"
  # A merge patch to the same count is a no-op; patching every pass heals drift.
  if scale "$want"; then
    [ "$want" != "$scaled" ] && echo "emulators: scaled to $want"
    scaled="$want"
  else
    echo "emulators: scaling to $want failed" >&2
  fi
  devices="$(adb devices 2>/dev/null | tail -n +2)"
  i=0
  while [ "$i" -lt "$want" ]; do
    host="emulator-$i.emulator:5555"
    state="$(printf '%s\n' "$devices" | grep -F "$(printf '%s\t' "$host")" | cut -f2)"
    eval "stuck=\${stuck_$i:-0}"   # passes this one has spent outside "device"
    case "$state" in
      device) stuck=0 ;;
      '') stuck=0; connect "$host" ;;
      *)
        stuck=$((stuck + 1))
        if [ "$stuck" -ge "$STALE" ]; then
          stuck=0
          adb disconnect "$host" >/dev/null 2>&1
          connect "$host"
        fi
        ;;
    esac
    eval "stuck_$i=$stuck"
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
