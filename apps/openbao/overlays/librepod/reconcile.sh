# OpenBao reconciler: the server pod's sidecar (base/helmrelease.yaml). Every
# 10 s, when this ConfigMap changed, it logs in as librepod-admin (written by
# the server's self-init) and makes OpenBao match: KV mounts apps/ and system/,
# a policy per *.hcl, a Kubernetes auth role per *.json. Nothing is pruned.
#
# Handover: the data volume carries the marker /openbao/data/bootstrapping
# from its first boot (seal-key-init) until the first pass whose mounts and
# policies are in place, just before the consumer roles are written. Only
# consumers ever store data, so while the marker exists the store holds
# nothing worth keeping, and a first boot that keeps failing for WIPE_AFTER
# seconds discards it: the server restarts on empty storage and self-inits
# again. After Handover nothing is ever discarded; failures only retry.
#
# The ConfigMap is substitute: disabled, so ${...} is safe from Flux.
set -u
trap 'exit 0' TERM INT
MARK=/openbao/data/bootstrapping
WIPE_AFTER="${WIPE_AFTER:-300}"
rm -rf /openbao/data/discard.* # leftovers of an interrupted start-over

apply() (
  set -e
  BAO_TOKEN="$(bao write -field=token auth/kubernetes/login role=librepod-admin \
    jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)"
  export BAO_TOKEN
  trap 'bao token revoke -self >/dev/null 2>&1' EXIT
  for m in apps system; do
    bao read "sys/mounts/$m" >/dev/null 2>&1 || bao secrets enable -path="$m" kv-v2
  done
  for f in /config/*.hcl; do bao policy write "$(basename "$f" .hcl)" "$f"; done
  rm -f "$MARK" # Handover
  for f in /config/*.json; do bao write "auth/kubernetes/role/$(basename "$f" .json)" @"$f"; done
)

start_over() {
  # The rename is atomic: the server sees the old store or none. SIGKILL, as
  # nothing of the discarded store needs flushing.
  mv /openbao/data/pebbledb "/openbao/data/discard.$$" 2>/dev/null
  pkill -KILL -f 'bao server'
  rm -rf /openbao/data/discard.*
}

self="$(sha256sum < /config/reconcile.sh)"
last="" failing_since=""
while :; do
  # A changed script takes over live.
  [ "$(sha256sum < /config/reconcile.sh)" = "$self" ] || exec /bin/sh /config/reconcile.sh
  sum="$(cat /config/*.hcl /config/*.json | sha256sum)"
  if [ "$sum" != "$last" ]; then
    apply # a plain call: `if apply` would switch off set -e inside it
    if [ $? -eq 0 ]; then
      last="$sum" failing_since=""
      touch /tmp/reconciled
    else
      rm -f /tmp/reconciled
      now="$(date +%s)"
      failing_since="${failing_since:-$now}"
      if [ -f "$MARK" ] && [ $((now - failing_since)) -ge "$WIPE_AFTER" ]; then
        echo "first boot failed for ${WIPE_AFTER}s before Handover: starting the store over" >&2
        start_over
        failing_since=""
      fi
    fi
  fi
  sleep 10 &
  wait $!
done
