# OpenBao old-device self-upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Device installed before PR #478 upgrades to the self-healing OpenBao bootstrap by itself, with nobody acting.

**Architecture:** A permanent Helm release rename (`openbao` → `openbao-server`, object names pinned by `fullnameOverride: openbao`)
makes helm-controller uninstall the old release once and install the new one, which recreates the StatefulSet whose immutable
fields changed while reattaching the same `data-openbao-0` claim. The reconciler sidecar mounts the seal volume and, while
`/openbao/seal/credentials.json` exists, adopts the old store with its root token (writes `librepod-admin`, unpins the CA),
revokes the token and deletes the file.

**Tech Stack:** OpenBao 2.7.1, chart 0.30.2, Flux helm-controller v1.6, POSIX sh (busybox), k3d/k3s, bash, yq v4.

**Spec:** `docs/superpowers/specs/2026-12-05-openbao-bootstrap-rethink.md` §7.3 (revised 2026-12-28), §7.2 last row, §10.

## Global Constraints

- Release name `openbao-server` is permanent; `fullnameOverride: openbao` keeps every object name (StatefulSet `openbao`, Service `openbao`, SA `openbao`, claim `data-openbao-0`).
- The pre-change reference is master `733fa56661915d4cd561f947928e0e9448b3f0c4`.
- No new images and no new Kubernetes RBAC: the reconciler stays the server image, with no API access.
- The adoption policy and role are exactly self-init's: policy text of `request "admin-policy"`, role `bound_service_account_names=openbao`, `bound_service_account_namespaces=openbao`, `token_policies=librepod-admin`, `token_ttl=5m`.
- The auth config rewrite sets only `kubernetes_host=https://kubernetes.default.svc:443`.
- The harness pins `rancher/k3s:v1.34.12-k3s1`; `WIPE_AFTER=30` in tests, 300 in production.
- Public repo: no personal hostnames, IPs, domains or device names anywhere (commits, PR, docs, comments).
- Scripts follow `CLAUDE.md`: logic in `scripts/*.sh`, workflow YAML stays one-line `run:`.

## Review Focus

1. **The server is not up when the reconciler first runs** (sidecar starts with the server): `bao token lookup` fails with a
   connection error or 503, and adoption must retry next pass, never delete `credentials.json`. Only an HTTP 403 means the
   token is dead. The legacy scenario hits this naturally (Task 1); the 403-only rule is in Task 2 Step 3.
2. **A crash after the revoke, before the file is deleted**: the next start finds a dead token and must delete the file and
   go Ready. Task 1 plants a dead-token `credentials.json` after the upgrade and restarts the pod.
3. **The adoption policy drifts from self-init's**: the migrated store's `librepod-admin` must be refused the same five paths.
   Task 1 runs the same `admin_is_narrow` checks on both stores.
4. **The stored old `file/` audit device cannot open `/openbao/audit/audit.log`** on the first new start: unsealing may fail.
   Task 2 Step 4 decides the `emptyDir` from the scenario's result.
5. **Somebody renames the release back or drops `fullnameOverride`**: the render step asserts `openbao-server`, and a dropped
   override fails the legacy scenario (new claim name, value gone).

---

### Task 1: The legacy-device scenario in the CI gate (failing first)

**Files:**
- Modify: `scripts/test-openbao-selfheal.sh`

**Interfaces:**
- Produces: `OLD` (reference commit), `$T/old/` (old overlay render: `objects.yaml`, `values.yaml`, chart dir), `old_install()`,
  `old_uninstall()`, `admin_is_narrow()`, `as_token <token> <shell>`; release name read from the HelmRelease as `$release`.

- [ ] **Step 1: Render with the HelmRelease's release name.** In the render step set
  `release=$(yq "$hr | .spec.releaseName // .metadata.name" "$T/overlay.yaml")` and use `helm template "$release"` in
  `install()`. (Task 2 adds the assertion on its value.)

- [ ] **Step 2: Extract `admin_is_narrow()`** from the five `refuses` lines of the fresh-boot step (same lines, now a
  function) and call it there.

- [ ] **Step 3: Render the old release.** After the current render, with `OLD=733fa56661915d4cd561f947928e0e9448b3f0c4`:
  fetch the commit if absent (`git cat-file -e "$OLD^{commit}" 2>/dev/null || git fetch -q --depth=1 origin "$OLD"`; CI
  checks out depth 1), `git archive "$OLD" apps/openbao | tar -x -C "$T/old"`, `kustomize build` its overlay, split it like
  the new one (values with `.injector.enabled = false`; objects without HelmRelease, HelmRepository and `IngressRoute`, whose
  CRD k3d lacks) and `helm pull` the old HelmRelease's own chart version into `$T/old`.

- [ ] **Step 4: Add `old_install()` and `old_uninstall()`.**
  - `old_install`: apply `$T/old/objects.yaml`, then `helm template openbao "$T/old/openbao" -n openbao -f "$T/old/values.yaml" --skip-tests | k apply -n openbao -f -`.
  - `old_uninstall` (what the rename's `helm uninstall` and Flux's prune delete): the same chart render plus the old objects
    except `Namespace` and `PersistentVolumeClaim`, piped to `k delete -n openbao --ignore-not-found --wait -f -`.

- [ ] **Step 5: Write the scenario**, after "killed before Handover", before the PASS line:

```bash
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
[ -z "$(as_token "$probe" 'bao read -field=kubernetes_ca_cert auth/kubernetes/config')" ] || fail "the CA is still pinned"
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
```

  `as_token <token> <shell>` runs `<shell>` in the server container with `BAO_TOKEN=<token>` (same shape as `as`). The old
  Job wrote `credentials.json` as uid 100, mode 600, which the reconciler (uid 100) can read and delete.

- [ ] **Step 6: Run it and see it fail.**
  Run: `bash scripts/test-openbao-selfheal.sh`
  Expected: every earlier scenario passes, then `FAIL: not within 600s: the old store to be adopted and go Ready`, with the
  reconciler log showing failed `librepod-admin` logins (the role does not exist on an old store). Fix harness errors until
  this is the failure.

- [ ] **Step 7: Commit**

```bash
git add scripts/test-openbao-selfheal.sh
git commit -m "test(openbao): an old-style Device must upgrade by itself (failing)"
```

### Task 2: Rename the release and adopt old stores

**Files:**
- Modify: `apps/openbao/base/helmrelease.yaml` (releaseName, fullnameOverride, reconciler seal mount, maybe the audit `emptyDir`)
- Modify: `apps/openbao/overlays/librepod/reconcile.sh`
- Modify: `docs/DECISIONS_LOG.md` (row 22), `docs/superpowers/specs/2026-12-05-openbao-bootstrap-rethink.md` (status line; §5.1 diagram: reconciler also mounts the seal volume)
- Test: `scripts/test-openbao-selfheal.sh` (from Task 1)

**Interfaces:**
- Consumes: Task 1's scenario and the render assertion on `openbao-server`.
- Produces: `adopt()` in `reconcile.sh`; `CREDS=/openbao/seal/credentials.json`.

- [ ] **Step 1: HelmRelease.** `spec.releaseName: openbao-server` with a one-line why (permanent, spec §7.3);
  `values.fullnameOverride: openbao`; add `- name: seal` / `mountPath: /openbao/seal` to the reconciler's `volumeMounts`.

- [ ] **Step 2: Guard the name.** In the harness render step add
  `[ "$release" = openbao-server ] || fail "the release name must stay openbao-server (spec 7.3)"`. Check the render:
  `helm template openbao-server <chart> -n openbao -f <values from kustomize build>` gives StatefulSet `openbao`, claim
  template `data`, SA `openbao`.

- [ ] **Step 3: `adopt()` in `reconcile.sh`**, a `( set -e ... )` subshell like `apply`, called plainly inside the
  `sum != last` block before `apply`, only when `[ -f "$CREDS" ]`. Behavior, in order:
  1. `BAO_TOKEN` = `root_token` from `$CREDS` (the old `store.sh` sed: `s/.*"root_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p`).
  2. `bao token lookup`: on failure, if its output contains `Code: 403` the token is dead (adopted before a crash) →
     `rm -f "$CREDS"`, return 0; any other failure (server not up, sealed) → return 1 and keep the file.
  3. `bao policy write librepod-admin -` with self-init's policy text, then
     `bao write auth/kubernetes/role/librepod-admin` with self-init's four fields, then
     `bao write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443`.
  4. `bao token revoke -self`, then `rm -f "$CREDS"`.
  Add one comment line above it pointing to spec §7.3, and update the header comment's first paragraph by one sentence.

- [ ] **Step 4: Run the gate.** Run: `bash scripts/test-openbao-selfheal.sh`. Expected: `PASS`.
  If the legacy scenario instead fails with the server unable to unseal and its log naming the `file/` audit device or
  `/openbao/audit/audit.log`: add `server.volumes` entry `- name: audit-legacy` / `emptyDir: {}` and `server.volumeMounts`
  entry `- name: audit-legacy` / `mountPath: /openbao/audit`, commented "stores from before PR #478 load their old file audit
  device once before dropping it (spec 7.3)", and rerun. If it passes without, leave the `emptyDir` out and change spec §7.3
  item 3 to say the stored device does not block unsealing.

- [ ] **Step 5: Docs.** DECISIONS row 22: one sentence that pre-change Devices upgrade themselves through the permanent release
  rename and the reconciler's adoption. Spec: status line ("Phase 1 plus the old-device self-upgrade, CI gate passes"); §5.1
  diagram line for the reconciler mentions the seal mount and the adoption.

- [ ] **Step 6: Policy spec test still passes.**
  Run: `cd ui/packages/server && ../../node_modules/.bin/vitest run src/onboarding/openbao-policy.spec.ts`
  Expected: 9 passed.

- [ ] **Step 7: Commit and push**

```bash
git add apps/openbao docs scripts
git commit -m "feat(openbao): Devices from before self-init upgrade themselves"
git push
```

  Expected: the PR's "OpenBao first boot self-heals" check passes.

### Task 3: Prove helm-controller's rename on the dev cluster (an old-style Device)

**Files:** none in the repo (cluster operations; kubeconfig `~/.kube/librepod-dev.config`, pass `--kubeconfig` on every call).

**Interfaces:**
- Consumes: the PR artifact `ghcr.io/librepod/marketplace/apps/openbao:pr-478`, published by `publish-apps` on the Task 2 push.

- [ ] **Step 1: Record the before state.** StatefulSet `openbao` is `OrderedReady` with `data,audit` templates; HelmRelease
  history name `openbao`; `data-openbao-0` volume name; ExternalSecrets in all namespaces `Ready=True` (count them).

- [ ] **Step 2: Hold the source on the PR artifact.** Find the Kustomization that applies `infrastructure/system-apps`
  (`kubectl get kustomization -n flux-system`) and `flux suspend` it, so it cannot revert the next change. Patch OCIRepository
  `openbao`: `ref.tag=pr-478` and drop `spec.verify` (PR artifacts are keyless-signed; the cluster verifies a key). Reconcile
  the source and the `openbao` Kustomization.

- [ ] **Step 3: Watch helm-controller do the rename.** Expected in order: HelmRelease events show uninstall of release
  `openbao` and install of `openbao-server`; StatefulSet `openbao` recreated with `Parallel` and only the `data` template;
  `openbao-0` `2/2` Ready; `data-openbao-0` same volume as Step 1; Job, CronJob and IngressRoute pruned.

- [ ] **Step 4: Verify the Device works.** Reconciler log shows the adoption and no errors; `credentials.json` gone (`ls`, never
  `cat`); every ExternalSecret from Step 1 `Ready=True` after a forced resync (`force-sync` annotation); marketplace-ui reads an
  app's settings (open an installed app's settings in the UI or its API); a pod restart comes back Ready.

- [ ] **Step 5: Leave dev consistent.** Keep the system-apps Kustomization suspended until the PR merges, then restore
  OCIRepository `openbao` (tag `2.7.1`, verify) by resuming it, so dev takes the merged artifact. Record this in the PR.

### Task 4: PR text

**Files:** the PR #478 body (via `gh pr edit 478 --body-file`, after checking `gh api user --jq .login` is `cyxou`).

- [ ] **Step 1:** Replace the Merge Danger paragraph about the manual §7.3 migration with: old Devices upgrade themselves
  (one minute without OpenBao, once); leftovers (`Secret/openbao-credentials` with a revoked token, the `audit-openbao-0`
  claim); the dev-cluster evidence from Task 3; door: one-way (adopted stores have no root token). Add the legacy scenario's
  line to the Evidence block.
