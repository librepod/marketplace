# OpenBao

Open-source (MPL-2.0) secrets management, API-compatible with HashiCorp Vault.
Installed via the official Helm chart in **standalone mode** (single replica,
`pebbledb` storage on a 10Gi PVC) with the agent **injector** enabled.

## Auto-unseal (static seal)

The server config uses OpenBao's builtin `seal "static"`: the master key is
wrapped by a 32-byte AES-256-GCM key stored as `/openbao/seal/unseal.key` on
the dedicated `openbao-seal` PVC (128Mi). The key is generated once by the
`seal-key-init` init container and never leaves that volume — so OpenBao comes
back **unsealed automatically** after pod restarts and node reboots.

> **Trust caveat**: the seal key sits on the NFS volume; anyone with
> cluster-admin or NFS access can read it and unseal the data. On a
> single-tenant LibrePod cluster this is the same trust domain as every other
> PVC-backed secret. There is no root token and no recovery key anywhere, so
> the seal key is the only thing that unlocks the data: back it up together
> with the data volume. A Device upgraded from the old bootstrap Job keeps
> `Secret/openbao-credentials` and the `audit-openbao-0` claim, which nothing
> in the pod can delete: the Secret holds the revoked root token and recovery
> keys, which open nothing on OpenBao 2.6+ with a static seal (spec §4.1).
> Delete both by hand if you like.

Key rotation is supported by the seal itself: generate a new key, then set
`current_key` to the new file and `previous_key` to the old one (with
matching `*_key_id` labels) and restart the server.

## First boot: self-init and the reconciler

Nothing outside the pod bootstraps OpenBao, and nothing ever needs a human:

1. `seal-key-init` creates the seal key once and, on a data volume with no
   store yet, the **Handover marker** `/openbao/data/bootstrapping`.
2. The server's **self-init** (`initialize "admin"` in the server config in
   `base/helmrelease.yaml`) runs once, on empty storage, before the API
   listens. It enables the **Kubernetes auth method** (no CA pinned: the
   pod's own CA is used, so logins survive a restore onto a new cluster; no
   static reviewer JWT: the chart binds the server ServiceAccount to
   `system:auth-delegator`) and writes the `librepod-admin` policy and role.
   No root token is kept.
3. The **reconciler** sidecar (`overlays/librepod/reconcile.sh`) logs in as
   `librepod-admin` with the pod's own ServiceAccount and, every 10 s when
   its ConfigMap changed, applies: KV v2 engines at **`apps/`** (app secrets,
   readable by ESO) and **`system/`** (infrastructure/DR secrets regular apps
   must not see, e.g. the step-ca CA backup), the policies, then removes the
   Handover marker, then writes the consumer roles. The pod is Ready only
   when the last pass succeeded.

Before Handover the store holds nothing that cannot be recreated. If a first
boot keeps failing for 5 minutes (a self-init that failed or was cut off, an
unusable store), the reconciler discards the store and kills the server,
which restarts on empty storage and self-inits again. After Handover the
store is never discarded; failures only retry.

`librepod-admin` can manage mounts, policies and roles, nothing else: no
`delete`, no secret paths, no auth config, and it is denied changes to its
own policy and role. Its tokens carry only that policy, not `default`, so no
other policy can take its rights away: no ConfigMap content, a `default.hcl`
included, can lock the reconciler out. Writing policies and roles is its job,
so it can grant any rights to any ServiceAccount, its own included: the
ConfigMap and the `openbao` ServiceAccount are the trust root, not this policy.

### Policies and roles

Every `*.hcl` and `*.json` listed in the overlay's `openbao-reconcile`
ConfigMap becomes a policy or a Kubernetes auth role named after its file.
Edits apply live, within about 30 s, with no restart and no version bump.
Nothing is pruned: a role or policy dropped from the ConfigMap stays in
OpenBao (harmless once its ServiceAccount is gone).

- `eso-read-apps` ← role `external-secrets` (SA `openbao-eso`, ns `openbao`):
  **read** `apps/*`
- `marketplace-ui-write-apps` + `marketplace-ui-system` ← role
  `marketplace-ui` (SA `marketplace-ui`, ns `marketplace-ui`):
  **create/update/read** `apps/*`, `system/marketplace-ui/*` (the first-run
  onboarding record) and `system/admin` (Casdoor's machine-generated admin
  password)
- `step-certificates-write-apps` + `step-ca-backup` ← role
  `step-certificates` (SA `step-ca-bootstrap-step-issuer`, ns `step-ca`):
  **create/update** `apps/step-ca` (public certs) and `system/step-ca`
  (full CA backup), see "LibrePod CA distribution" below
- `step-ca-restore` ← role `step-ca-restore` (SA `step-ca-restore`,
  ns `step-ca`): **read** `system/step-ca` only, for the step-ca
  initContainer restoring the CA from backup on an empty PVC
- `gogs-write-apps` ← role `gogs` (SA `gogs-publish-source-auth`, ns
  `gogs`): **write** `apps/user-apps-source` only

There is deliberately **no OIDC/SSO auth method**: it would make openbao
depend on the IdP chain (the step-ca CA + casdoor-sso-controller). openbao is
a system app and stays independent of all of that.

## Access

There is no root token, no recovery key and no browser route. Maintainers log
in with a ServiceAccount token, through the same roles the platform uses:

- **Inspect** mounts, policies and roles as `librepod-admin`, from the
  reconciler container:
  ```sh
  kubectl -n openbao exec openbao-0 -c reconciler -- sh -c \
    'BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=librepod-admin jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token) && export BAO_TOKEN && bao list auth/kubernetes/role'
  ```
- **Read or seed** an app's entry as `marketplace-ui`:
  ```sh
  JWT=$(kubectl -n marketplace-ui create token marketplace-ui)
  kubectl -n openbao exec openbao-0 -c openbao -- sh -c \
    'BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=marketplace-ui jwt="$1") && export BAO_TOKEN && bao kv put apps/<app> KEY=value' _ "$JWT"
  ```

## Audit log

The declarative `stdout` audit device writes the audit trail to the server
container's log (`kubectl -n openbao logs openbao-0 -c openbao`), so there is
no audit volume and nothing to rotate. Entries carry the role and
ServiceAccount, not a human identity.

## External Secrets integration

A `ClusterSecretStore` named `openbao` is provisioned cluster-wide from
`infrastructure/system-configs` (openbao itself is a system app,
`infrastructure/system-apps/openbao.yaml`), authenticating via the
Kubernetes auth method:

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: demo
  namespace: anywhere
spec:
  refreshInterval: 5m
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: demo-secret
  data:
    - secretKey: password
      remoteRef:
        key: apps/demo   # KV v2: engine-relative path
        property: password
```

## LibrePod CA distribution (`apps/step-ca`)

The step-ca root + intermediate certificates (public material, no keys) are
distributed to consumer namespaces through the store — producer-push,
consumer-pull:

- the **step-certificates bootstrap Job** (in `step-ca`) publishes both certs
  into KV at **`apps/step-ca`** (keys `root_ca.crt`, `intermediate_ca.crt`)
  on every run, authenticating with kubernetes-auth role `step-certificates`
  (policy `step-certificates-write-apps`: write-only on that one path).
  Publication is best-effort by design — that Job gates
  `step-issuer -> casdoor -> openbao`, so it must never block on openbao; a
  cold-boot run simply skips and the next one (its TTL'd Job re-runs every
  ~10m) retries;
- consumer namespaces sync `Secret/step-certificates-certs` from that path
  via an ExternalSecret (docs/sso-app-author-guide.md).

The same Job also writes the **CA backup** to KV at **`system/step-ca`**
(full material: certs, private keys, `ca.json`/`defaults.json`, both
passwords; policy `step-ca-backup`). When the step-ca PVC turns up empty,
the step-certificates initContainer restores the CA from it (role
`step-ca-restore`, read-only) instead of minting a new root — a wiped PVC
must not silently rotate the device's trust anchor. `system/` is a separate
engine because `eso-read-apps` reads all of `apps/*`: regular apps can
never reach the private keys.

openbao itself never reads from the step-ca namespace and consumes no part
of the CA — the only coupling is the writer role above (the store admitting
a producer, same as marketplace-ui). CA rotation propagates through the same
loops: the step-certificates Job re-publishes from its PVC every ~10m, and
ESO re-syncs consumers per their `refreshInterval`.

## TLS

All traffic is in-cluster HTTP (`http://openbao.openbao.svc:8200`); there is
no IngressRoute and nothing consumes TLS here.

## Version bumps

Update together: `metadata.yaml` `spec.version` and the overlay
`patch-helmrelease.yaml` chart `version` (the chart's baked appVersion is the
server and reconciler image). The PR runs `scripts/test-openbao-selfheal.sh`,
which boots the new chart through every first-boot failure.

## Operational notes

- **Sealed pod?** With the static seal this should not happen. If the seal
  key file is lost after Handover, the data cannot be decrypted by anyone.
- **Reinstall**: NFS rebinds same-named PVCs, so the seal key and the data
  survive; self-init is skipped on the existing store and the reconciler
  re-applies the ConfigMap. No Secret is involved, no manual step.
- **Device restore**: the same holds on a new cluster, because the Kubernetes
  auth method uses the pod's CA rather than a pinned one.
- **Tests**: `bash scripts/test-openbao-selfheal.sh` runs the first-boot
  failures, restart, Reinstall, Device restore and live edits on k3d.
- **HA**: intentionally single-replica — Raft/integrated storage on NFS is a
  corruption risk and there is no quorum on single-device clusters.
