#!/usr/bin/env bash
# CI gate for apps/openbao: a first boot converges with nobody acting, and a
# store past Handover is never discarded. Boots the overlay's own chart values
# and openbao-reconcile ConfigMap on throwaway k3d clusters.
# Design: docs/superpowers/specs/2026-12-05-openbao-bootstrap-rethink.md (section 7.2).
# Usage: bash scripts/test-openbao-selfheal.sh        (KEEP=1 keeps the clusters)
# Needs docker, k3d, helm, kustomize and yq v4. kubectl runs inside the k3d
# node, so no host kubeconfig is read or written.
set -euo pipefail
cd "$(dirname "$0")/.."

A=openbao-selfheal B=openbao-selfheal-restore CL=$A
WIPE_AFTER=30                               # the reconciler's start-over window, 300 s in production
# The k3s LibrePod devices run (os repo flake.nix, k3s_1_34); k3d's own default differs per build.
K3S_IMAGE=${K3S_IMAGE:-rancher/k3s:v1.34.12-k3s1}
STORE=/var/lib/rancher/k3s/storage/openbao  # on the node; the StorageClass below names dirs <ns>/<pvc>/vol
DATA=$STORE/data-openbao-0/vol SEAL=$STORE/openbao-seal/vol
T=$(mktemp -d)

k() { docker exec -i "k3d-$CL-server-0" kubectl "$@"; }
on_node() { docker exec -i "k3d-$CL-server-0" sh -c "$1"; }
step() { printf '\n=== %s\n' "$*"; }
fail() {
  echo "FAIL: $*" >&2
  if docker inspect "k3d-$CL-server-0" >/dev/null 2>&1; then
    k -n openbao get pods -o wide >&2 || true
    k -n openbao get events --sort-by=.lastTimestamp 2>&1 | tail -15 >&2 || true
    for c in openbao reconciler; do
      echo "--- logs $c" >&2; k -n openbao logs openbao-0 -c "$c" --tail=40 >&2 || true
    done
  fi
  exit 1
}
cleanup() { rm -rf "$T"; [ -n "${KEEP:-}" ] || k3d cluster delete "$A" "$B" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# waitfor <seconds> <what> <command...>: poll until the command succeeds.
waitfor() {
  local secs=$1 what=$2 end=$((SECONDS + $1)); shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || fail "not within ${secs}s: $what"
    sleep 3
  done
}
ready() { [ "$(k -n openbao get pod openbao-0 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
server_up() { [ "$(k -n openbao get pod openbao-0 -o jsonpath='{.status.containerStatuses[?(@.name=="openbao")].ready}')" = true ]; }
restarts() { k -n openbao get pod openbao-0 -o jsonpath='{.status.containerStatuses[?(@.name=="openbao")].restartCount}'; }
marker() { on_node "test -e $DATA/bootstrapping"; }

# as <role> <jwt> <shell>: run <shell> in the server container, logged in as <role>.
as() { k -n openbao exec openbao-0 -c openbao -- sh -c "BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login role=$1 jwt=$2) && export BAO_TOKEN && $3"; }
admin() { as librepod-admin @/var/run/secrets/kubernetes.io/serviceaccount/token "$1"; }
ui() { as marketplace-ui "$(k -n marketplace-ui create token marketplace-ui)" "$1"; }
eso() { as external-secrets "$(k -n openbao create token openbao-eso)" "$1"; }
value() { eso 'bao kv get -field=v apps/selfheal'; }

# refuses <shell>: librepod-admin must get "permission denied" for <shell>.
refuses() {
  local out
  if out=$(admin "$1" 2>&1); then fail "librepod-admin was allowed: $1"; fi
  grep -q 'permission denied' <<<"$out" || fail "expected permission denied for: $1; got: $out"
}
admin_is_narrow() {
  refuses 'echo "path \"*\" { capabilities = [\"sudo\"] }" | bao policy write librepod-admin -'
  refuses 'bao write auth/kubernetes/role/librepod-admin token_ttl=1h'
  refuses 'bao read auth/kubernetes/config'
  refuses 'bao read apps/data/selfheal'
  refuses 'bao secrets disable apps'
  # No `default` on its tokens: else a `deny` in a ConfigMap's default.hcl locks it out for good.
  local got
  got=$(k -n openbao exec openbao-0 -c openbao -- bao write -field=token_policies auth/kubernetes/login role=librepod-admin jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)
  [ "$got" = "[librepod-admin]" ] || fail "librepod-admin tokens carry other policies: $got"
}
# as_token <token> <shell>: run <shell> in the server container with <token>.
as_token() { k -n openbao exec openbao-0 -c openbao -- sh -c "BAO_TOKEN=$1 && export BAO_TOKEN && $2"; }

step "render apps/openbao/overlays/librepod"
kustomize build apps/openbao/overlays/librepod > "$T/overlay.yaml"
hr='select(.kind == "HelmRelease")'
cm='select(.kind == "ConfigMap" and .metadata.name == "openbao-reconcile")'
release=$(yq "$hr | .spec.releaseName // .metadata.name" "$T/overlay.yaml")
[ "$release" = openbao-server ] || fail "the release name must stay openbao-server (spec 7.3)"
yq "$hr | .spec.values" "$T/overlay.yaml" > "$T/values.yaml"
yq -i '.injector.enabled = false |
  (.server.extraContainers[] | select(.name == "reconciler") | .env) += [{"name": "WIPE_AFTER", "value": "'"$WIPE_AFTER"'"}]' "$T/values.yaml"
yq 'select(.kind != "HelmRelease" and .kind != "HelmRepository")' "$T/overlay.yaml" > "$T/objects.yaml"
helm pull openbao --repo "$(yq 'select(.kind == "HelmRepository") | .spec.url' "$T/overlay.yaml")" \
  --version "$(yq "$hr | .spec.chart.spec.version" "$T/overlay.yaml")" --untar -d "$T" >/dev/null
# Self-init (the chart values) and adopt() (reconcile.sh) each write librepod-admin: the two copies must match.
R=apps/openbao/overlays/librepod/reconcile.sh
hr_policy=$(sed -n '/<<-POLICY/,/^ *POLICY$/p' "$T/values.yaml" | sed '1d;$d;s/^ *//')
sh_policy=$(sed -n "/librepod-admin - <<'EOF'/,/^EOF\$/p" "$R" | sed '1d;$d')
[ -n "$hr_policy" ] && [ "$hr_policy" = "$sh_policy" ] || fail "the librepod-admin policy differs between self-init and adopt()"
hr_role=$(sed -n '/request "admin-role"/,/^ *}$/p' "$T/values.yaml" | grep -E '^ *(bound|token)_' |
  sed -E 's/^ *([a-z_]+) *= *(.*)$/\1=\2/; s/[]["]//g' | sort)
sh_role=$(sed -n '/role\/librepod-admin bound/,/token_ttl/p' "$R" | tr ' \\' '\n\n' | grep -E '^(bound|token)_' | sort)
[ -n "$hr_role" ] && [ "$hr_role" = "$sh_role" ] || fail "the librepod-admin role differs between self-init and adopt()"
want_policies=$({ yq "$cm | .data | keys | .[]" "$T/objects.yaml" | sed -n 's/\.hcl$//p'; printf '%s\n' librepod-admin default root; } | sort)
want_roles=$({ yq "$cm | .data | keys | .[]" "$T/objects.yaml" | sed -n 's/\.json$//p'; echo librepod-admin; } | sort)

# This test applies the overlay without Flux, so check here what Flux's
# postBuild substitution would do: it rewrites every ${...} in objects that do
# not opt out, and BASE_DOMAIN is the only variable the openbao Kustomization sets.
leaks=$(yq 'select(.metadata.annotations["kustomize.toolkit.fluxcd.io/substitute"] != "disabled")' "$T/overlay.yaml" |
  grep -n '\${' | grep -v '\${BASE_DOMAIN[}:]' || true)
[ -z "$leaks" ] || { echo "$leaks" >&2; fail "Flux postBuild would rewrite the lines above: annotate their object substitute: disabled"; }

# The pre-change release, for the old-style Device scenario. CI checks out depth 1.
OLD=733fa56661915d4cd561f947928e0e9448b3f0c4
git cat-file -e "$OLD^{commit}" 2>/dev/null || git fetch -q --depth=1 origin "$OLD"
mkdir "$T/old"
git archive "$OLD" apps/openbao | tar -x -C "$T/old"
kustomize build "$T/old/apps/openbao/overlays/librepod" > "$T/old/overlay.yaml"
yq "$hr | .spec.values | .injector.enabled = false" "$T/old/overlay.yaml" > "$T/old/values.yaml"
# k3d has no IngressRoute CRD
yq 'select(.kind != "HelmRelease" and .kind != "HelmRepository" and .kind != "IngressRoute")' "$T/old/overlay.yaml" > "$T/old/objects.yaml"
helm pull openbao --repo "$(yq 'select(.kind == "HelmRepository") | .spec.url' "$T/old/overlay.yaml")" \
  --version "$(yq "$hr | .spec.chart.spec.version" "$T/old/overlay.yaml")" --untar -d "$T/old" >/dev/null

cluster() {
  k3d cluster create "$CL" --image "$K3S_IMAGE" --no-lb --api-port 127.0.0.1:0 \
    --kubeconfig-update-default=false --kubeconfig-switch-context=false \
    --k3s-arg '--disable=traefik@server:*' --k3s-arg '--disable=metrics-server@server:*' --wait >/dev/null
  # nfs-client stand-in: Retain and a fixed <ns>/<pvc> path, like nfs-subdir, so
  # a Reinstall rebinds to the same data. Plus the consumer marketplace-ui.
  k apply -f - >/dev/null <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: nfs-client
provisioner: rancher.io/local-path
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
parameters:
  # newer local-path-provisioner requires the pattern to start with "<ns>/<pvc>/"
  pathPattern: "{{ .PVC.Namespace }}/{{ .PVC.Name }}/vol"
---
apiVersion: v1
kind: Namespace
metadata:
  name: marketplace-ui
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: marketplace-ui
  namespace: marketplace-ui
EOF
}

# install [values] [configmap]: what Flux applies, the overlay's plain objects
# (optionally one replaced) and then the chart.
install() {
  k apply -f - < "$T/objects.yaml" >/dev/null
  [ -z "${2:-}" ] || k apply -f - < "$2" >/dev/null
  helm template "$release" "$T/openbao" -n openbao -f "${1:-$T/values.yaml}" --skip-tests | k apply -n openbao -f - >/dev/null
}
uninstall() { k delete ns openbao --wait --timeout=180s >/dev/null; }
old_chart() { helm template openbao "$T/old/openbao" -n openbao -f "$T/old/values.yaml" --skip-tests; }
old_install() { k apply -f - < "$T/old/objects.yaml" >/dev/null; old_chart | k apply -n openbao -f - >/dev/null; }
# What the rename's helm uninstall and Flux's prune delete: all but the namespace and the claims.
old_uninstall() {
  { old_chart; echo ---; yq 'select(.kind != "Namespace" and .kind != "PersistentVolumeClaim")' "$T/old/objects.yaml"; } |
    k delete -n openbao --ignore-not-found --wait -f - >/dev/null
  k -n openbao wait --for=delete pod/openbao-0 --timeout=120s >/dev/null 2>&1 || true  # else ready() sees the old pod
}
wipe() { uninstall; k delete pv --all >/dev/null; on_node "rm -rf $STORE"; }  # a device that never booted

check_store() {
  local got
  got=$(admin 'bao policy list') || fail "librepod-admin cannot log in"
  [ "$(sort <<<"$got")" = "$want_policies" ] || fail "policies: got [$got], want [$want_policies]"
  got=$(admin 'bao list -format=json auth/kubernetes/role' | yq -p json '.[]' | sort)
  [ "$got" = "$want_roles" ] || fail "roles: got [$got], want [$want_roles]"
  for m in apps system; do
    admin "bao read -field=options sys/mounts/$m" | grep 'version:2' >/dev/null || fail "$m/ is not a kv-v2 mount"
  done
}

step "fresh boot: Ready by itself, Handover done, the store complete, nothing to steal"
cluster
install
waitfor 600 "a fresh boot to go Ready" ready  # includes image pulls on a new cluster
! marker || fail "the Handover marker outlived a successful first boot"
check_store
ui 'bao kv put apps/selfheal v=one' >/dev/null || fail "marketplace-ui cannot write apps/"
[ "$(value)" = one ] || fail "external-secrets cannot read what marketplace-ui wrote"
[ -z "$(k -n openbao get secrets -o name)" ] || fail "Secrets exist in namespace openbao"
k -n openbao logs openbao-0 -c openbao | grep '"type":"response"' >/dev/null || fail "no audit entries on the server's stdout"
admin_is_narrow

step "restart: unseals by itself, keeps its data, no new marker"
k -n openbao delete pod openbao-0 --wait >/dev/null
waitfor 180 "Ready after a restart" ready
! marker || fail "a restart re-created the Handover marker"
[ "$(value)" = one ] || fail "the value did not survive a restart"

step "live change: a role edit and a reconcile.sh edit apply without a restart"
uid=$(k -n openbao get pod openbao-0 -o jsonpath='{.metadata.uid}') r=$(restarts)
yq "$cm" "$T/objects.yaml" > "$T/live.yaml"
yq -i '.data["marketplace-ui.json"] |= (from_yaml | .token_ttl = "21m" | to_json(0)) |
  .data["reconcile.sh"] = "touch /tmp/reexec-proof\n" + .data["reconcile.sh"]' "$T/live.yaml"
k apply -f - < "$T/live.yaml" >/dev/null
ttl_applied() { [ "$(admin 'bao read -field=token_ttl auth/kubernetes/role/marketplace-ui')" = 1260 ]; }
reexeced() { k -n openbao exec openbao-0 -c reconciler -- test -f /tmp/reexec-proof; }
waitfor 240 "the role edit to apply live" ttl_applied
waitfor 30 "the reconciler to re-exec its edited script" reexeced
[ "$(k -n openbao get pod openbao-0 -o jsonpath='{.metadata.uid}')" = "$uid" ] && [ "$(restarts)" = "$r" ] ||
  fail "the live change restarted the server"

step "after Handover the store is never discarded, even when nothing can log in"
on_node "cat $SEAL/unseal.key" > "$T/unseal.key"
head -c 32 /dev/urandom | on_node "cat > $SEAL/unseal.key"
k -n openbao delete pod openbao-0 --wait >/dev/null
sleep $((WIPE_AFTER + 40))
! ready || fail "the server went Ready with the wrong seal key"
on_node "test -d $DATA/pebbledb && ! ls -d $DATA/discard.* && ! test -e $DATA/bootstrapping" >/dev/null 2>&1 ||
  fail "the store was touched after Handover"
on_node "cat > $SEAL/unseal.key" < "$T/unseal.key"
k -n openbao delete pod openbao-0 --wait >/dev/null
waitfor 180 "Ready with the seal key back" ready
[ "$(value)" = one ] || fail "the value did not survive a failed unseal"

step "Reinstall: the namespace deleted and recreated keeps the store, no Secrets"
uninstall
install
waitfor 300 "Ready after a Reinstall" ready
! marker || fail "a Reinstall re-created the Handover marker"
[ "$(value)" = one ] || fail "the value did not survive a Reinstall"
check_store
[ -z "$(k -n openbao get secrets -o name)" ] || fail "Secrets exist in namespace openbao after a Reinstall"

step "Device restore: the volumes copied to a cluster with another CA"
k -n openbao scale statefulset openbao --replicas=0 >/dev/null
k -n openbao wait --for=delete pod/openbao-0 --timeout=120s >/dev/null 2>&1 || true
ca_a=$(on_node 'cat /var/lib/rancher/k3s/server/tls/server-ca.crt')
CL=$B
cluster
on_node 'mkdir -p /var/lib/rancher/k3s/storage'
CL=$A on_node 'tar -C /var/lib/rancher/k3s/storage -cf - openbao' | on_node 'tar -C /var/lib/rancher/k3s/storage -xf -'
[ "$(on_node 'cat /var/lib/rancher/k3s/server/tls/server-ca.crt')" != "$ca_a" ] || fail "both clusters share a CA"
install
waitfor 600 "Ready after a Device restore" ready  # a new cluster pulls images again
[ "$(value)" = one ] || fail "the value did not survive a Device restore"
check_store
k3d cluster delete "$B" >/dev/null
CL=$A

step "failed self-init: a broken stanza, then the fixed release, starts the store over by itself"
wipe
sed -E 's/^( *)initialize "[^"]+" \{$/&\n\1  request "bogus" {\n\1    operation = "update"\n\1    path      = "sys\/no-such-endpoint"\n\1  }/' \
  "$T/values.yaml" > "$T/bogus.yaml"
grep -q no-such-endpoint "$T/bogus.yaml" || fail "no initialize stanza in the server config to break"
install "$T/bogus.yaml"
crashed() { [ "$(restarts)" -ge 1 ]; }
waitfor 180 "the broken self-init to fail" crashed
marker || fail "no Handover marker on a fresh volume"
install
waitfor 420 "the fixed release to converge" ready
k -n openbao logs openbao-0 -c reconciler | grep 'starting the store over' >/dev/null ||
  fail "converged without a start-over, so the scenario tested nothing"
! marker || fail "the Handover marker outlived a successful first boot"
check_store

step "killed before Handover: the marker survives, a stuck first boot starts over, the fix converges"
wipe
yq "$cm"' | .data["zz-broken.hcl"] = "not a policy {"' "$T/objects.yaml" > "$T/broken.yaml"
install "$T/values.yaml" "$T/broken.yaml"
waitfor 180 "the server to self-init" server_up
sleep 12  # one reconcile period: the pass fails on the broken policy, before Handover
marker || fail "Handover happened despite a policy that cannot be written"
k -n openbao delete pod openbao-0 --grace-period=0 --force >/dev/null 2>&1
waitfor 180 "the killed pod to come back" server_up
marker || fail "the Handover marker did not survive a kill before Handover"
r=$(restarts)
started_over() { k -n openbao logs openbao-0 -c reconciler | grep 'starting the store over' >/dev/null && [ "$(restarts)" -gt "$r" ]; }
waitfor $((WIPE_AFTER + 90)) "the reconciler to kill the running server and start over" started_over
k apply -f - < "$T/objects.yaml" >/dev/null  # the fixed release
# Refresh the ConfigMap volume now rather than at the kubelet's next periodic sync.
k -n openbao annotate pod openbao-0 selfheal/poke="$(date +%s)" --overwrite >/dev/null
waitfor 300 "the fixed policies to converge" ready
! marker || fail "the Handover marker outlived a successful first boot"
check_store

step "old-style Device: the pre-change release upgrades by itself"
wipe
old_install
job_done() { [ "$(k -n openbao get job openbao-bootstrap -o jsonpath='{.status.succeeded}')" = 1 ]; }
waitfor 900 "the old bootstrap Job to complete" job_done
root=$(k -n openbao get secret openbao-credentials -o jsonpath='{.data.root-token}' | base64 -d)
probe=$(as_token "$root" 'bao token create -orphan -field=token')  # test-only: outlives the root token's revoke
ui 'bao kv put apps/selfheal v=one' >/dev/null || fail "marketplace-ui cannot write apps/ on the old release"
vol=$(k -n openbao get pvc data-openbao-0 -o jsonpath='{.spec.volumeName}')
on_node "test -s $SEAL/credentials.json" || fail "the old release left no credentials.json to adopt from"
old_uninstall
install
waitfor 600 "the old store to be adopted and go Ready" ready
[ "$(value)" = one ] || fail "the value did not survive the upgrade"
[ "$(k -n openbao get pvc data-openbao-0 -o jsonpath='{.spec.volumeName}')" = "$vol" ] || fail "the upgrade bound a new data volume"
! on_node "test -e $SEAL/credentials.json" || fail "credentials.json outlived the adoption"
! as_token "$root" 'bao token lookup' >/dev/null 2>&1 || fail "the old root token still works"
ca=$(as_token "$probe" 'bao read -field=kubernetes_ca_cert auth/kubernetes/config') || fail "the probe token cannot read the auth config"
[ -z "$ca" ] || fail "the CA is still pinned"
! marker || fail "an adopted store got the Handover marker"
check_store
admin_is_narrow
printf '{"root_token":"%s"}' "$root" |   # a crash after the revoke: the file outlived it
  on_node "cat > $SEAL/credentials.json && chown 100:1000 $SEAL/credentials.json && chmod 600 $SEAL/credentials.json"
k -n openbao delete pod openbao-0 --wait >/dev/null
gone() { ! on_node "test -e $SEAL/credentials.json"; }
waitfor 180 "Ready with a dead token left behind" ready
waitfor 30 "the dead token's file to be deleted" gone
as_token "$probe" 'bao token revoke -self' >/dev/null

step "PASS: every scenario converged with nobody acting"
