# OpenBao bootstrap rethink — Design

**Status:** design approved 2026-12-08; Phase 1 plus the old-device self-upgrade (§7.3) implemented on branch
`feat/openbao-self-healing-bootstrap`, and its CI gate passes (§8.2).
**Date:** 2026-12-05, revised 2026-12-08
**Scope:** `apps/openbao/` (the bootstrap and audit-rotation components, HelmRelease values, overlay),
`infrastructure/system-apps/openbao.yaml`, `scripts/test-openbao-bootstrap-budget.sh`,
`ui/packages/server/src/onboarding/openbao-policy.spec.ts`, and the root-token recipes in the README, skills and decisions log.
Spike: a throwaway local k3d harness, superseded by `scripts/test-openbao-selfheal.sh`.
**Related:** PR #360 and PR #445 (both merged; #445 is `3ad2309` on master); beads nrr, c9s, khf, vuy, jzr.
**Terms:** **Device**, **Reinstall**, **Device restore**, **Handover** and **Break-glass** are defined in `GLOSSARY.md`.

## 1. Verdict

**Simplify, and make the store heal itself.** Keep OpenBao and keep the static seal. Replace the `openbao-bootstrap` Job, its
`store-credentials` sidecar, the `openbao-credentials` Secret, the seal-volume `credentials.json` copy, the `policies-version`
annotation, the audit-rotation CronJob and the UI IngressRoute with:

- a self-init stanza in the server config. It runs once, on the first start against empty storage, and creates only what the
  reconciler needs to log in;
- an in-pod reconciler built from the same image. It applies mounts, policies and roles from a ConfigMap at start and on any
  change, and before **Handover** it starts the store over by itself when the first boot fails;
- a `bootstrapping` marker on the data volume, which is the only evidence that allows a wipe.

No root token, recovery key or other credential exists after the first boot, and no step anywhere asks a human to act.
About 700 lines are deleted and about 130 added, plus a CI test of about 170 lines.

## 2. Goal and the Handover rule

LibrePod is for home users with no system-administration knowledge. The bootstrap must converge from any state with nobody
touching anything. A half-bootstrapped **Device** is unacceptable, and so is asking a user to open a terminal.

One rule makes that possible without risking user data:

- **Before Handover the store is disposable.** No consumer has a role yet, so no app, user or producer can have written
  anything. Whatever is in the store, the reconciler can recreate it. Any first-boot failure is fixed by discarding the store and
  starting over.
- **After Handover the store is precious, and is never wiped automatically.** The design removes every way the platform could
  break it, so it never needs to be.

Handover is the moment the reconciler deletes the `bootstrapping` marker. It does so immediately before it writes the consumer
roles. A wipe needs the marker to be present, so a missing marker always means "keep". The marker lives on the data volume, so
it travels with the data through a **Reinstall** or a **Device restore**.

## 3. Current state (master at `3ad2309`)

### 3.1 What runs

- **Server:** chart 0.30.2, standalone, pebbledb, a `seal "static"` key at `file:///openbao/seal/unseal.key`
  (`apps/openbao/base/helmrelease.yaml`). The `seal-key-init` busybox init container writes 32 random bytes once onto the
  separate `openbao-seal` PVC (`apps/openbao/base/pvc.yaml`). A declarative `file` audit device writes to the audit PVC.
- **Bootstrap Job** (`apps/openbao/components/bootstrap/`, 7 files, 417 lines):
  - Lifecycle: `backoffLimit: 6`, a Job-wide `activeDeadlineSeconds: 900`, `ttlSecondsAfterFinished: 600` from #445
    (`job.yaml:15,18,25`), and `openbao.librepod/policies-version: "8"` (`job.yaml:36`).
  - Images: the openbao image, pinned in the overlay with `newTag: 2.7.1` as a cross-renderer exception, and `alpine/k8s:1.34.9`.
  - `bootstrap.sh` runs on a 780 s budget. It waits on the API, on the credentials handshake and on unseal, runs
    `bao operator init` (`:93`), then uses the root token to enable `apps/` and `system/` kv-v2, enable and configure Kubernetes
    auth with the CA **pinned** (`:121-123`), write 7 policies and write 5 roles.
  - `store.sh` mirrors the full init JSON, root token included, into Secret `openbao-credentials` and into
    `/seal/credentials.json`, and later restores whichever copy survived.
- **Audit rotation** (`components/audit-rotation/`, 104 lines): a daily `alpine/k8s` CronJob whose Role grants `pods/exec` on
  every pod in the namespace, to rename the log and `kill -HUP` the server.
- **Flux:** `infrastructure/system-apps/openbao.yaml` sets `force: true` (a completed Job is immutable), `timeout: 20m` (sized
  above the Job deadline) and `wait: true`. `clusters/librepod/system-apps.yaml` has no `wait`, so nothing downstream is gated on
  the Job; ESO, marketplace-ui, step-ca and gogs retry until their roles exist.
- **Consumers** all use Kubernetes auth: ESO (`external-secrets`, SA `openbao-eso`), marketplace-ui
  (`ui/packages/server/src/installed/openbao.client.ts` maps 5xx/429 to a retryable error), the step-ca bootstrap and restore,
  and the gogs `publish-auth` Job. The step-ca and gogs Jobs carry `ttlSecondsAfterFinished: 600`, so Flux recreates them and
  they run again within one interval.
- **Humans and skills** read the root token from the Secret for the UI login (`apps/openbao/README.md`, `DECISIONS_LOG.md`
  row 13) and to seed KV (`.claude/skills/verify-app/SKILL.md`, `.claude/skills/librepod-app/SKILL.md`).

### 3.2 Who writes what, where

```
  Job openbao-bootstrap  (900 s Job-wide deadline, backoff 6, TTL 600, force-recreated, re-run every Flux interval)
  |-- bootstrap (openbao image, tag pinned in overlay)
  |      bao operator init ------------------------------> OpenBao storage (data PVC)
  |      root token: mounts, k8s auth (CA pinned),
  |      7 policies, 5 roles ----------------------------> OpenBao storage
  '-- store-credentials (alpine/k8s)
         init JSON --> /seal/credentials.json (seal PVC) and Secret openbao-credentials (k3s datastore)
  seal-key-init --> /seal/unseal.key --> server auto-unseal
  audit-rotation CronJob (alpine/k8s) --pods/exec--> openbao-0: rename + HUP
  humans, skills --Secret root-token--> UI login, KV seeding
```

## 4. Analysis

### 4.1 Nothing needs a root token after first boot

No runtime consumer uses it; every workload logs in through Kubernetes auth. Its only users are the Job's own re-runs, two
skills that seed KV, and the README's UI login. The README's "lost token? mint a new root from the recovery keys" no longer
works on 2.7.1: 2.5.3 disabled the unauthenticated `sys/generate-root/*` endpoints by default (GH-2912) and 2.6.0 moved
`bao operator generate-root` to authenticated endpoints (GH-3190, GH-3041). With a static seal the recovery keys cannot decrypt
the barrier either. Sources: [CHANGELOG](https://github.com/openbao/openbao/blob/main/CHANGELOG.md),
[generate-root API](https://openbao.org/docs/api/system/generate-root/).

So the token protects nothing at runtime. It sits in the k3s datastore, on NFS and in the unencrypted nightly backup, and losing
both copies costs user data: the Job's only way to converge is "Wipe the data PVC" (`bootstrap.sh:83`).

### 4.2 Self-init needs a reconciler

- The `initialize` stanza runs once, on the first start against empty storage, in-process before the HTTP listeners start
  (`internal/command/server.go`, v2.7.1). It requires auto-unseal, generates no recovery keys, and revokes the root token
  afterwards, including on failure paths (GH-3346).
- A failed self-init is permanent for that storage: the next start refuses to unseal (spike, §8.1).
- The policy set has changed at least seven times (`policies-version` is at 8), so day-2 changes need something that
  re-applies. OpenBao's self-init RFC describes this split: self-init sets up "an initial policy, and an auth method", and
  "subsequent configuration could be entirely declarative" ([self-init](https://openbao.org/docs/configuration/self-init/),
  [profiles](https://openbao.org/docs/concepts/profiles/)).
- Kubernetes auth must leave `kubernetes_ca_cert` unset. The plugin then uses the pod's own CA and service-account token
  ([Kubernetes auth API](https://openbao.org/docs/api/auth/kubernetes/)), which is what makes a **Device restore** work. With the
  old CA pinned, every login returns 403 after a restart (spike, §8.1).

### 4.3 Seal key placement

The key sits on its own 128Mi PVC, apart from the data PVC, so losing the data volume cannot strand it. It is in the same trust
domain as all PVC data: whoever reads the NFS export or the backup gets the key and the ciphertext. With no CA pinned, they can
also run that data in a cluster of their own and log in as admin. That is the **Device restore** property seen from the
attacker's side, so the backup stays a full compromise under this design. The design removes only the extra token, which today
sits next to the key in `credentials.json`.

The real exposure is set by the os repo, and is tracked there rather than here:

- `modules/nfs/default.nix` exports `/exports/k3s` to `*` with `rw,no_root_squash` and opens TCP 2049, although the provisioner
  only mounts over loopback. Restricting the export to loopback protects every app, not just OpenBao.
- `modules/borgmatic/default.nix` runs `borg init --encryption=none`.
- `modules/common/backup-hooks/scripts/pre-backup.sh` scales down only Deployments, so OpenBao's pebbledb and the seal key are
  archived hot.

| Option | Confidentiality | Restore | Cost |
|---|---|---|---|
| Keep the seal PVC on NFS (chosen) | None against export or backup access | Key and data restore together | 0 |
| Key in a Kubernetes Secret | Slightly better on the LAN | The k3s datastore is not backed up, so a restore strands the data | Small, and wrong |
| Key from host TPM / systemd-creds | Good against disk or backup theft | A new device cannot decrypt old backups without key escrow | A product decision plus os work |
| Encrypt the borg repo | Good for backup media, all apps | Needs passphrase escrow | os work |

### 4.4 Failure inventory

| Mode | Evidence | Current design | This design |
|---|---|---|---|
| Slow image pull on cold boot | bead nrr: `alpine/k8s` took about 6 min, outlasting the handshake | Two images; pull time counts against the Job-wide 900 s deadline | No Job, no deadline, no second image. A slow pull delays readiness; nothing gives up |
| Partial init | bead khf: the deadline can kill `bao operator init` late, leaving an initialized store with no credentials; remedy is a PVC wipe | A window of seconds to minutes; needs a human | Self-init takes about 56 ms. Any failure before Handover triggers an automatic start-over |
| Deadline kills | bead c9s: a transient API hang, then terminal `DeadlineExceeded` | `activeDeadlineSeconds: 900` | None |
| Flux wedges on a Failed Job | c9s; #445 | Fixed by `ttlSecondsAfterFinished` (#445) | No Job |
| Hourly re-runs | #445 | A pod, two images, a root-token read and a full rewrite every Flux interval | Re-applies on pod start and on ConfigMap change only |
| Policies-version bump dance | the spec test pinned a stale value twice (beads gfv, vuy) | Every change needs a manual annotation bump | A content hash in the loop |
| Credentials/data mismatch | `bootstrap.sh:65-73`, `:82-85` | One branch needs a human; the other destroys data | No credentials exist |
| Restore onto a new cluster CA | `bootstrap.sh:121-123` pins the CA | Recovers only if the Job re-runs with a surviving root token | CA never pinned |
| Root token exposure | `store.sh` stores the full init JSON | Token in the k3s datastore, on NFS and in the backup | No token exists |
| `pods/exec` on every pod | `components/audit-rotation/role.yaml` | Exec reaches no credential | Would become an admin path (exec into `openbao-0` yields the admin role), so the component is deleted |
| Version lockstep | overlay `images: newTag: 2.7.1` | Manual lockstep on chart bumps | The sidecar image comes from the chart's own expression; the pin is deleted |
| Self-init stanza rejected by a future version | GH-2883 (2.6.0): unknown self-init keys are an error | n/a | Crash loop, even on stores past Handover. Caught by the CI test on the bump PR (§7.2) |
| Hot backup of pebbledb | `pre-backup.sh` | Same | Same (os repo) |

### 4.5 Alternatives

| Option | Trade-offs |
|---|---|
| **A1: self-init, in-pod reconciler, marker-gated start-over (chosen)** | No credentials, no Job, live config changes, no second image pin, every first-boot failure heals. The reconciler shares the server's process namespace and data volume (objection 9) |
| A1b: the reconciler as its own Deployment and SA | Exec into `openbao-0` stops being an admin path. But it needs the cross-renderer image pin back, another pod and RBAC, and it cannot see the server process or data volume, so the start-over needs API access to delete the pod |
| A2: self-init only | Runs once; the seven policy and role changes so far could never reach an initialized device |
| A3: keep a Job, without credentials | Drops the handshake and the mismatch branches, keeps the deadline, the TTL workaround, hourly re-runs, the annotation and the image pin |
| A4: an operator or config controller | A new system app, CRDs, RBAC and an upstream cadence, for 7 policies and 5 roles on one node |

Rejected outright:

- **marketplace-ui owns the config.** Circular: it needs its own role before it can write anything.
- **Drop OpenBao for plain Kubernetes Secrets.** Secrets live in the k3s datastore, which is not backed up, so every user setting
  and generated secret would be lost on a **Device restore**.

## 5. Design

### 5.1 The pod

```
  Flux: OCIRepository openbao --> Kustomization openbao (wait) --> HelmRelease (RetryOnFailure) + ConfigMap openbao-reconcile

  pod openbao-0   (shareProcessNamespace: true, podManagementPolicy: Parallel, all containers uid 100)
  |-- init  seal-key-init   /openbao/seal/unseal.key once (seal PVC)
  |                         no /openbao/data/pebbledb --> touch /openbao/data/bootstrapping
  |-- server openbao         static seal auto-unseal; pebbledb on the data PVC; audit to stdout
  |                         self-init, empty storage only: k8s auth + config (no CA), policy + role librepod-admin
  '-- reconciler            same image; ConfigMap at /config, data PVC at /openbao/data, seal PVC; BAO_ADDR=127.0.0.1:8200
                            seal/credentials.json present (old Device): adopt with its root token, revoke, delete (§7.3)
                            pass: login -> mounts -> policies -> HANDOVER (rm marker) -> roles -> revoke
                            before Handover, failing 5 min: discard pebbledb, kill bao server --> fresh self-init

  consumers (own SA --k8s login--> role --> policy): ESO, marketplace-ui, step-certificates, step-ca-restore, gogs
```

Volumes: the seal PVC and the data PVC, plus an `emptyDir` at `/openbao/audit` for stores from before this change (§7.3).
`auditStorage` is disabled.

`podManagementPolicy: Parallel` replaces the chart's `OrderedReady` default. Under `OrderedReady` the StatefulSet controller
never replaces a pod that is not Ready, so a release fixing a broken first boot would never reach the pod. With one replica,
`Parallel` changes nothing else.

### 5.2 Self-init stanza

Added to the server config in `apps/openbao/base/helmrelease.yaml`.

```hcl
initialize "admin" {
  request "enable-kubernetes-auth" {
    operation = "update"
    path      = "sys/auth/kubernetes"
    data      = { type = "kubernetes" }
  }
  request "configure-kubernetes-auth" {
    operation = "update"
    path      = "auth/kubernetes/config"
    data      = { kubernetes_host = "https://kubernetes.default.svc:443" }   # no CA: use the pod's
  }
  request "admin-policy" {
    operation = "update"
    path      = "sys/policies/acl/librepod-admin"
    data = {
      policy = <<-EOF
        path "sys/mounts/*"                        { capabilities = ["create", "read", "update"] }
        path "sys/policies/acl/*"                  { capabilities = ["create", "read", "update", "list"] }
        path "auth/kubernetes/role/*"              { capabilities = ["create", "read", "update", "list"] }
        path "auth/token/revoke-self"              { capabilities = ["update"] }
        path "sys/policies/acl/librepod-admin"     { capabilities = ["deny"] }
        path "auth/kubernetes/role/librepod-admin" { capabilities = ["deny"] }
      EOF
    }
  }
  request "admin-role" {
    operation = "update"
    path      = "auth/kubernetes/role/librepod-admin"
    data = {
      bound_service_account_names      = ["openbao"]
      bound_service_account_namespaces = ["openbao"]
      token_policies                   = ["librepod-admin"]
      token_no_default_policy          = true
      token_ttl                        = "5m"
    }
  }
}
```

Self-init is the only writer of the Kubernetes auth config, the admin policy and the admin role. The admin policy grants no
`delete`, no KV data path and no access to `auth/kubernetes/config`, and it denies writes to its own policy and role. Its role sets `token_no_default_policy`, so no other policy, `default` included,
can add a `deny` to its tokens. So the reconciler cannot lock itself out, whatever its ConfigMap says. It is still root-equivalent by escalation:
it can write a new policy and attach it to a consumer role. Nothing uses that.

The audit device moves to stdout, so container logs hold the audit trail and nothing needs rotating:

```hcl
audit "stdout" {
  type    = "file"
  path    = "stdout/"
  options = { file_path = "stdout" }
}
```

### 5.3 The marker

`seal-key-init` also mounts the `data` volume and adds one line:

```sh
[ -e /openbao/data/pebbledb ] || touch /openbao/data/bootstrapping
```

It runs before the server on every pod start. A fresh volume gets the marker before the server can create any storage. A volume
with data keeps whatever state it has.

### 5.4 The reconciler

An `extraContainers` entry. Its image is
`'{{ .Values.server.image.registry }}/{{ .Values.server.image.repository }}:{{ .Values.server.image.tag | default (trimPrefix "v" .Chart.AppVersion) }}'`,
rendered by the chart's `tpl`, so there is no second version pin. It mounts ConfigMap `openbao-reconcile` (`reconcile.sh`,
7 `*.hcl` policies, 5 `*.json` roles) at `/config` and the `data` volume at `/openbao/data`. Its readiness probe is
`test -f /tmp/reconciled`.

`apps/openbao/overlays/librepod/reconcile.sh`, comments trimmed:

```sh
set -u
trap 'exit 0' TERM INT
MARK=/openbao/data/bootstrapping
WIPE_AFTER="${WIPE_AFTER:-300}"           # tests shorten it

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
  rm -f "$MARK"                           # Handover: from here on the store is never wiped
  for f in /config/*.json; do bao write "auth/kubernetes/role/$(basename "$f" .json)" @"$f"; done
)

start_over() {                            # only before Handover: nothing in the store is worth keeping
  mv /openbao/data/pebbledb "/openbao/data/discard.$$" 2>/dev/null
  pkill -KILL -f 'bao server'             # SIGKILL: nothing of the discarded store needs flushing
}

self="$(sha256sum < /config/reconcile.sh)"
last="" failing_since=""
while :; do
  [ "$(sha256sum < /config/reconcile.sh)" = "$self" ] || exec /bin/sh /config/reconcile.sh
  rm -rf /openbao/data/discard.* 2>/dev/null  # retried each pass: NFS holds .nfs* files until the killed server is gone
  sum="$(cat /config/*.hcl /config/*.json | sha256sum)"
  if [ "$sum" != "$last" ]; then
    apply                                 # plain call: `if apply` would switch off set -e inside
    if [ $? -eq 0 ]; then
      last="$sum" failing_since=""
      touch /tmp/reconciled
    else
      rm -f /tmp/reconciled
      now="$(date +%s)"; failing_since="${failing_since:-$now}"
      if [ -f "$MARK" ] && [ $((now - failing_since)) -ge "$WIPE_AFTER" ]; then
        echo "first boot failed for ${WIPE_AFTER}s before Handover: starting the store over" >&2
        start_over; failing_since=""
      fi
    fi
  fi
  sleep 10 & wait $!
done
```

Properties:

- **Order of a pass:** mounts and policies, then Handover, then roles. A crash before Handover leaves a disposable store. A crash
  after it leaves a store that only needs its roles, which the next pass writes.
- **Ready means the last pass succeeded.** A failing change shows the pod as `1/2`. Flux shows it only during a Helm install or
  upgrade, which waits for readiness; a ConfigMap change alone does not trigger one, so a later failure shows on the pod and in
  its logs. The chart's Service sets `publishNotReadyAddresses: true` (chart `values.yaml:853`), so consumers keep reaching the
  server while the reconciler is not Ready.
- **Edits to `reconcile.sh` take effect live:** the loop re-execs itself when the script's hash changes.
- **Start-over is safe against races.** The rename is atomic, so the server sees either the old directory or none. If the server
  restarts between the rename and the kill, the next kill or the next 5-minute window covers it. A deterministic failure, such
  as a broken stanza in a release, loops harmlessly until a fixed release arrives.
- **After Handover nothing is ever wiped;** failures only retry.
- **No pruning.** A role or policy removed from the ConfigMap stays in OpenBao. The admin policy cannot delete, and a leftover
  role whose ServiceAccount is gone grants nothing.

### 5.5 What the user sees

Nothing. marketplace-ui's waking screen shows until the platform is ready. The step-ca and gogs producer Jobs fail their logins
until their roles exist, then run again when Flux recreates them, within one Flux interval. Bead jzr tracks a missed recreate
tick, which can stretch that wait.

Onboarding's own start-over is marketplace-ui's concern, not this design's. Its onboarding record in `system/` already carries a
generation, and a retry reuses the first generated admin password.

## 6. Failure handling

| Failure | What happens, with nobody acting |
|---|---|
| Slow image pull or slow API on first boot | Passes retry every 10 s; after 5 minutes before Handover, a free start-over |
| Power cut at any point of the first boot | Before Handover: start-over. After: nothing to lose; the next pass finishes the roles |
| Self-init fails or is killed halfway | The server refuses to unseal or serves without Kubernetes auth; the reconciler cannot log in; start-over after 5 minutes |
| Seal key regenerated before Handover | The server cannot unseal; start-over |
| Restart, upgrade, node reboot | Static-seal auto-unseal; the reconciler re-applies |
| **Reinstall** | PVs are retained and rebound; self-init is skipped; the reconciler re-applies |
| **Device restore** onto a new cluster | The CA is read from the pod, so logins work |
| Policy or role change | Applied live within about 30 s; a failure retries and shows the pod not Ready |
| A release with a broken stanza or role | Before Handover: start-over loop until the fixed release. After: retries until the fixed release. Caught before release by the CI test (§7.2) |
| Seal key lost after Handover | Unrecoverable under any design: the data cannot be decrypted. The seal volume is in the same backup as the data |

## 7. Plan

### 7.1 Phase 1: one marketplace PR, rebased on master

1. `apps/openbao/base/helmrelease.yaml`: add the self-init stanza; replace the audit block with the stdout device; drop
   `auditStorage` (the chart default is off); add `shareProcessNamespace: true`, `podManagementPolicy: Parallel`, the marker
   line and `data` mount on `seal-key-init`, the reconciler container and the `openbao-reconcile` volume.
2. `apps/openbao/overlays/librepod/`: drop `components/bootstrap`, `components/audit-rotation`, `ingressroute.yaml`, the
   `images:` pin and the audit storage-class patch. Replace the `openbao-policies` generator with `openbao-reconcile`
   (`reconcile.sh`, `policies/*.hcl`, `roles/*.json`), keeping `disableNameSuffixHash` (the HelmRelease mounts it by name) and
   annotating it `kustomize.toolkit.fluxcd.io/substitute: disabled` (Flux would rewrite `${WIPE_AFTER:-300}`). Do not reuse
   `openbao-config`, which the chart already uses.
3. Delete `apps/openbao/components/bootstrap/`, `apps/openbao/components/audit-rotation/` and
   `scripts/test-openbao-bootstrap-budget.sh`.
4. `infrastructure/system-apps/openbao.yaml` and the Kustomization template in `apps/openbao/metadata.yaml`: drop
   `force: true` and the `traefik` dependency (it served the IngressRoute); keep `timeout: 20m`, reworded as the health window
   of a cold boot that includes one start-over.
5. Rewrite `openbao-policy.spec.ts` against `roles/*.json`: every policy a role names exists as a `.hcl` file; the marketplace-ui
   binding is correct; no file is named `librepod-admin`.
6. Update the root-token recipes in `apps/openbao/README.md`, the verify-app and librepod-app skills:
   - KV seeding: `kubectl create token marketplace-ui -n marketplace-ui`, then log in with `role=marketplace-ui`;
   - inspection: exec into the reconciler container and log in with `role=librepod-admin`.
7. `docs/DECISIONS_LOG.md`: add a row for this design and mark row 13 **Superseded**. Row 13 stays true until this PR lands, so
   the row ships with it.
8. Add the CI gate (§7.2). The PR must pass it.

Closed by Phase 1: beads nrr, c9s, khf (no Job, no `operator init`) and vuy (the version assertion disappears).

### 7.2 CI gate: `scripts/test-openbao-selfheal.sh`

Tier 2 cannot gate this change. `run-tier2.sh` builds the commit's `ui/` but bootstraps from the published `bootstrap` OCI
artifact, so openbao runs from the released manifests, and the workflow runs only on master pushes under `ui/**` and nightly.

So the spike harness becomes `scripts/test-openbao-selfheal.sh`: k3d, the chart and values from `kustomize build` of the
overlay, the overlay's plain objects including the ConfigMap, `WIPE_AFTER=30`, a Retain `nfs-client` StorageClass with
`<ns>/<pvc>` paths, the injector disabled. `.github/workflows/openbao-selfheal.yaml` runs it on PRs that touch
`apps/openbao/**`, the script or the workflow. Scenarios, in order:

| Scenario | Pass condition |
|---|---|
| Render | Outside objects annotated `substitute: disabled`, no `${...}` other than `BASE_DOMAIN` that Flux's `postBuild` would rewrite |
| Fresh boot | Ready; marker gone; exactly the ConfigMap's policies and roles plus `librepod-admin`; `apps/` and `system/` kv-v2; marketplace-ui writes, ESO reads; zero Secrets; audit entries on the server's stdout; `librepod-admin` refused its own policy and role, the auth config, secret data and unmounting |
| Restart | Ready again; no new marker; ESO reads the value |
| Live change | A role edit and a `reconcile.sh` edit apply without a restart or a bump; the script re-execs itself |
| Precious store is never wiped | After Handover, swap the seal key so unsealing fails: after `WIPE_AFTER` + 40 s the store is untouched; put the key back and it recovers with its data |
| **Reinstall** | Namespace deleted and recreated: same data, store complete, zero Secrets |
| **Device restore** | Volumes copied to a second cluster with a different CA: logins work, data present |
| Failed self-init | Boot with a bogus request in the stanza, then apply the good values: the not-Ready pod is replaced, the reconciler logs a start-over, Ready with a complete store |
| Killed before Handover | Hold the first boot before Handover with a policy that cannot be written, then force-delete the pod: the marker survives; after `WIPE_AFTER` the reconciler kills the running server and starts over; the fixed ConfigMap converges |
| **Old-style Device** upgrades by itself | Boot the pre-change overlay (master `733fa56`, its chart rendered as release `openbao`) until its Job completes, and store a value; then delete what the rename's uninstall and Flux's prune delete (everything old but the namespace and the claims) and install the new release `openbao-server`. Ready; the value present; `data-openbao-0` is the same volume; `credentials.json` gone; the old root token refused; `kubernetes_ca_cert` empty; `librepod-admin` refused the same paths as on a fresh boot; no marker; a leftover `credentials.json` holding a dead token is deleted on the next start. helm-controller's own rename is proven on the dev cluster |

Chart bumps are manual (no Renovate manager covers the chart pin), so a bump PR touches `apps/openbao/**` and runs this test
too. That is the protection against a future version rejecting the stanza.

### 7.3 Devices installed before this change upgrade themselves

*Revised 2026-12-28: the manual migration is replaced. Nobody can reach a fleet **Device**, so no step may ask anyone to act.*

A **Device** that predates this change runs the old StatefulSet (`OrderedReady`, data and audit volume templates) and an
initialized store. Its root token is still in `/openbao/seal/credentials.json` (the old Job back-filled that copy on every run),
and its Kubernetes auth config pins the cluster CA. The new artifact reaches it like any manifest change, on the same `2.7.1` tag
(as with Traefik, `DECISIONS_LOG.md` row 18), and it can arrive from any earlier release. Three things must happen, all with
nobody acting:

1. **The StatefulSet is recreated by a Helm release rename.** `podManagementPolicy` and `volumeClaimTemplates` cannot change
   on a live StatefulSet, so an in-place upgrade fails forever. The HelmRelease sets `releaseName: openbao-server` and
   `values.fullnameOverride: openbao`. helm-controller treats a changed release name as a new release: it uninstalls release
   `openbao` once and installs `openbao-server`. Every object keeps its name, so the new StatefulSet `openbao` binds the
   existing `data-openbao-0` claim. Claims made from volume templates survive an uninstall, because the chart leaves
   `persistentVolumeClaimRetentionPolicy` unset; the seal claim belongs to the kustomize base and is not touched. Cost: about a
   minute without OpenBao, once per **Device**; consumers retry. A fresh install just installs `openbao-server`.
   The name stays `openbao-server` for good. Renaming back would reinstall every **Device** again, and a **Device** that was
   offline through the renamed release would then upgrade its old StatefulSet in place and fail forever.
2. **The reconciler adopts the store with the old root token, then revokes it.** The reconciler also mounts the seal volume.
   At the start of a pass, if `/openbao/seal/credentials.json` exists, it reads `root_token` from it and, with that token,
   writes the `librepod-admin` policy and role exactly as self-init does, rewrites `auth/kubernetes/config` with only
   `kubernetes_host` (dropping the pinned CA), revokes the token and deletes the file. The writes are idempotent, so a crash
   before the revoke repeats them on the next pass. A token that no longer works means the adoption already finished before a
   crash: the file is deleted and the pass goes on. The store has data, so `seal-key-init` never gives it the marker: it is
   past **Handover** and is never discarded.
3. **The old audit device can still open its log.** The store remembers the old declared `file/` audit device and loads it on
   the first start, before dropping it as undeclared, so it must be able to open `/openbao/audit/audit.log` then. The server
   mounts an `emptyDir` at `/openbao/audit`, and keeps it for **Devices** that arrive later. The CI scenario confirmed it is
   needed: without it the server logs `unable to open "/openbao/audit/audit.log"` and `failed to setup audit table`, and stays
   sealed.

Flux prunes what it applied: the Job, the CronJob, the IngressRoute and the old policies ConfigMap. Two things stay behind,
because nothing in the new pod can delete Kubernetes objects (the image has no HTTP client able to send a DELETE):
`Secret/openbao-credentials`, holding the revoked token and recovery keys that 2.7.1 accepts on no unauthenticated endpoint
(§4.1), and the `audit-openbao-0` claim with the old audit log, whose sensitive values are HMAC'd.

Approaches considered for the StatefulSet:

| Option | Trade-off |
|---|---|
| **Rename the Helm release, keep object names (chosen)** | No new code, nothing left running; one minute of downtime per **Device**, once |
| A one-time Job that orphan-deletes the StatefulSet and deletes the Secret and audit claim | Cleanest **Device**, near-zero downtime; brings back a second image, a Job and its Flux wedge risk |
| Keep `OrderedReady` and the audit volume template | No migration of the StatefulSet; a release that leaves the pod not Ready can never be fixed by a later release without a human |

Proof: the CI scenario "**Old-style Device** upgrades by itself" (§7.2), and the dev cluster, which runs the old StatefulSet,
upgrading through real Flux before the PR merges.

### 7.4 Follow-ups, outside this PR

- Bead jzr: the producer Jobs' recreate cadence.
- os repo issues: restrict the NFS export to loopback, encrypt the borg repo, quiesce StatefulSets during backup (§4.3).

## 8. Evidence

### 8.1 Spike results (2026-12-05)

Environment: k3d v5.9.0 with k3s v1.32.5; chart 0.30.2, image `quay.io/openbao/openbao:2.7.1`; a local-path StorageClass with
`pathPattern: "{{ .PVC.Namespace }}/{{ .PVC.Name }}"` and `Retain`, standing in for nfs-subdir; the injector disabled. All
commands run from `spike/openbao-self-init/` with `CHART=<untarred chart>`.

| Step | Command | Outcome |
|---|---|---|
| Self-init failure | `bash spike.sh selfinit-fail` | Run 1 exits 1: `request.[bogus (1)]: failed to evaluate request`. Run 2, on the same storage with the bad request removed, exits 1: `self-initialization failed: refusing to unseal` |
| Fresh install | `bash spike.sh up` | Initialized and unsealed; `apps/` and `system/` are kv-v2; 7+1 policies, 5+1 roles; no Job, no Secret; the marketplace-ui SA wrote `apps/spike` |
| First-boot timing | pod logs | Self-init plus unseal at +5 s (self-init took 56 ms); first reconcile at +20 s; Ready at +23 s |
| Restart | `bash spike.sh restart` | Unsealed; the ESO SA's login reads the value |
| **Reinstall** | `bash spike.sh reinstall` | PVs rebound to the same directories; config intact; value present; zero Secrets |
| **Device restore** | `bash spike.sh restore` | Second cluster, different `server-ca.crt`, storage copied cold: admin and ESO logins work; value present |
| Pinned CA | manual: old CA written into `auth/kubernetes/config`, pod restarted | Every login returns 403 and the pod stays not Ready. With no root token this is unrecoverable, which is why only self-init writes the auth config |
| Data wiped, seal key kept | `bash spike.sh wipe-data` | Fresh self-init; reconciled after one retry; `kubernetes_ca_cert: ""` |
| Live role change | `token_ttl` 20m → 21m in the ConfigMap | Applied in about 30 s, no restart, no bump |

The spike also found a bug: the first version used `if apply; then`, which switches off `set -e` inside the function, so a
failed login carried on into 15 calls with no token. A plain call fixed it.

### 8.2 Proven by the CI gate (2026-12-08)

`scripts/test-openbao-selfheal.sh` passed every scenario of §7.2 locally on k3d v5.9.0 (k3s v1.32.5), chart 0.30.2, against the
Phase 1 overlay. Beyond the spike, that run proves:

- The start-over through the shared process namespace, both ways: against a server crashlooping on a failed self-init (the
  rename alone does it) and against a running server held before Handover (`pkill -KILL` restarts it, the restart count rises,
  and it self-inits on the empty store).
- The marker: created on a fresh volume, kept across a forced pod delete before Handover, not re-created by a restart or a
  Reinstall, and removed by the first good pass. The start-over clock, at `WIPE_AFTER=30`.
- After Handover nothing is discarded: with a wrong seal key, the store sat untouched for `WIPE_AFTER` + 40 s.
- The `deny` entries and the narrow admin policy: `librepod-admin` gets `permission denied` on its own policy and role, on
  `auth/kubernetes/config`, on secret data and on unmounting `apps/`.
- The stdout audit device, and the live re-exec on a `reconcile.sh` edit.

Found while building the gate: the chart's `podManagementPolicy: OrderedReady` default blocks the fix-up rollout. With it, a
crashlooping `openbao-0` was not replaced 150 s after the good values were applied (same pod UID; the StatefulSet's current and
update revisions differ). With `Parallel` the same scenario converges.

Still unproven:

- A server that comes up serving without Kubernetes auth after a cut-off self-init. The test cannot produce that state on
  purpose; if it exists, the reconciler's logins fail and the same start-over applies.
- Real NFS, the real ESO controller and Flux HelmRelease semantics. One manual cold boot on a dev cluster closes them.

## 9. Objections

1. **"An automatic wipe can destroy user data."** It needs the marker, which only a fresh volume gets and which is removed
   before any consumer can log in. A missing or lost marker means keep. The marker travels with the data, so a **Reinstall** or a
   **Device restore** carries the right state.
2. **"No root token means no Break-glass."** Nothing in the platform can lock the store any more: self-init is the only writer of
   the auth config, and the admin policy cannot touch the auth config, its own policy or its own role. A home user could not
   use a Break-glass anyway. The documented one is already broken on 2.7.1 (§4.1).
3. **"A failed self-init is a permanent crash loop."** True for that storage, which is why the reconciler starts it over. It can
   only happen before Handover.
4. **"A sidecar ties OpenBao's pod health to the reconciler."** The Service publishes not-ready addresses, so a failing reconcile
   shows as not Ready without cutting traffic. A crashing sidecar restarts only itself.
5. **"Exec into `openbao-0` is an admin path."** True. The only non-human holder of `pods/exec` there, the audit-rotation
   CronJob, is deleted. Anyone else with exec in that namespace is already a cluster admin.
6. **"A future version can reject the stanza."** GH-2883 made unknown keys an error, and a rejected config crash-loops even a
   store past Handover, with no start-over. The stanza uses only `operation`/`path`/`data`, and every chart bump runs the CI test.
7. **"Reconciling only on change misses drift."** Every pod start re-applies. Drift would need someone with exec rights.
8. **"#445 already fixed the wedge."** It kept the hourly re-runs, the version annotation, both mismatch branches, the khf
   window and the root token in three places. This design removes those classes and deletes code.
9. **"The shared process namespace lets the reconciler read the server's files, the seal key included."** Same pod, same image,
   our own script, and the seal key is on the same NFS export anyway. It is what makes the start-over possible without giving
   anything API rights to delete pods.

## 10. Decisions (2026-12-08)

| Topic | Decision |
|---|---|
| Approach | A1 with the marker-gated start-over, as one PR rebased on master; it also deletes #445's TTL |
| Break-glass | None |
| Auth config | Written only by self-init; never by the reconciler |
| Admin policy | Narrow and fixed at first boot: no delete, no data, no auth config, deny on itself |
| Failed first boot | Automatic start-over before Handover; never after |
| Readiness | Reflects the last pass |
| `reconcile.sh` edits | Applied live by re-exec |
| Pruning removed roles and policies | No |
| Audit | Stdout only; audit PVC and audit-rotation deleted |
| OpenBao UI IngressRoute | Deleted; no human login exists for it |
| Devices predating this change | Upgrade themselves (§7.3, revised 2026-12-28): a one-time Helm release rename recreates the StatefulSet, and the reconciler adopts the store with the old root token, then revokes it. The release name `openbao-server` is permanent |
| Gate | `scripts/test-openbao-selfheal.sh` in CI on `apps/openbao/**`; Tier 2 cannot see branch manifests |
| os-repo exposure | Separate os-repo issues; not part of this design |
| Decision record | A `DECISIONS_LOG.md` row superseding row 13, shipped with Phase 1 |
