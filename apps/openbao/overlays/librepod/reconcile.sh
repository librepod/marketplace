# OpenBao reconciler: the server pod's sidecar (base/helmrelease.yaml). Every
# 10 s, when this ConfigMap changed, it logs in as librepod-admin (written by
# the server's self-init) and makes OpenBao match: KV mounts apps/ and system/,
# a policy per *.hcl, a Kubernetes auth role per *.json. Nothing is pruned.
# A store from before self-init is adopted first, with the root token its old
# bootstrap Job left on the seal volume.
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
CREDS=/openbao/seal/credentials.json

# Spec 7.3: give an old store self-init's librepod-admin, unpin the CA, then
# revoke the root token and delete its file. Idempotent until the revoke.
adopt() (
  set -e
  BAO_TOKEN="$(sed -n 's/.*"root_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CREDS")"
  export BAO_TOKEN
  if ! out="$(bao token lookup 2>&1)"; then
    # 403: revoked by an adoption that crashed before deleting the file.
    # Anything else (server not up, sealed): keep the file, retry next pass.
    case "$out" in *"Code: 403"*) rm -f "$CREDS"; exit 0 ;; esac
    echo "$out" >&2
    exit 1
  fi
  bao policy write librepod-admin - <<'EOF'
path "sys/mounts/*"                        { capabilities = ["create", "read", "update"] }
path "sys/policies/acl/*"                  { capabilities = ["create", "read", "update", "list"] }
path "auth/kubernetes/role/*"              { capabilities = ["create", "read", "update", "list"] }
path "auth/token/revoke-self"              { capabilities = ["update"] }
path "sys/policies/acl/librepod-admin"     { capabilities = ["deny"] }
path "auth/kubernetes/role/librepod-admin" { capabilities = ["deny"] }
EOF
  bao write auth/kubernetes/role/librepod-admin bound_service_account_names=openbao \
    bound_service_account_namespaces=openbao token_policies=librepod-admin token_no_default_policy=true token_ttl=5m
  bao write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443
  bao token revoke -self
  rm -f "$CREDS"
)

apply() (
  set -e
  BAO_TOKEN="$(bao write -field=token auth/kubernetes/login role=librepod-admin \
    jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)"
  export BAO_TOKEN
  trap 'bao token revoke -self >/dev/null 2>&1' EXIT
  for m in apps system; do
    bao read "sys/mounts/$m" >/dev/null 2>&1 || bao secrets enable -path="$m" kv-v2
  done
  # [ -e ]: an unmatched glob stays literal in sh
  for f in /config/*.hcl; do [ -e "$f" ] || continue; bao policy write "$(basename "$f" .hcl)" "$f"; done
  rm -f "$MARK" # Handover
  for f in /config/*.json; do [ -e "$f" ] || continue; bao write "auth/kubernetes/role/$(basename "$f" .json)" @"$f"; done
)

start_over() {
  # The rename is atomic: the server sees the old store or none. SIGKILL, as
  # nothing of the discarded store needs flushing. The loop deletes the
  # discarded store once the dying server lets go of it.
  mv /openbao/data/pebbledb "/openbao/data/discard.$$" 2>/dev/null
  pkill -KILL -f 'bao server'
}

self="$(sha256sum < /config/reconcile.sh)"
last="" failing_since=""
while :; do
  # A changed script takes over live.
  [ "$(sha256sum < /config/reconcile.sh)" = "$self" ] || exec /bin/sh /config/reconcile.sh
  # Discarded stores; retried every pass, as NFS keeps files a killed process held (.nfs*) until it is gone.
  rm -rf /openbao/data/discard.* 2>/dev/null
  sum="$(cat /config/*.hcl /config/*.json 2>/dev/null | sha256sum)"
  if [ "$sum" != "$last" ]; then
    adopted=0
    if [ -f "$CREDS" ]; then adopt; adopted=$?; fi
    apply # a plain call: `if apply` would switch off set -e inside it
    if [ $? -eq 0 ] && [ "$adopted" -eq 0 ]; then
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
