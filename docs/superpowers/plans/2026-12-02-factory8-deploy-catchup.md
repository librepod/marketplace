# apps/factory8: catch up with factory8's `deploy/` (M7/M8) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A catalog install of `apps/factory8` gets what factory8's `deploy/` has since M7/M8 — a workspace StorageClass and PVC-delete for the worker, session logs on their own volume, the session viewer behind SSO with its bearer-token gate, the Collie inbox, and the ship flow's settings — so a step can run and a question can be answered from the phone.

**Architecture:** Everything is kustomize. The session StorageClass + PVC join the existing `components/factory8-sandboxes/`; the viewer and the inbox become two new kustomize Components composed from `base/kustomization.yaml` (the repo has no optional install-time components yet, #258); their IngressRoutes go in the overlay. The viewer's token Middleware — a secret inside a non-Secret resource, which nothing installed can template — is server-side-applied every 30 s by a `curlimages/curl` sidecar whose projected ServiceAccount token is scoped to `patch`/`create` on `middlewares` in `factory8-sandboxes`. Settings stay on the OpenBao + ESO path; the only `${…}` in the render is `${BASE_DOMAIN…}`.

**Tech Stack:** Kustomize v5 (Components), Flux Kustomization CR (`postBuild.substitute`), ExternalSecrets Operator `2.11.0`, Traefik `v3.7.13` (IngressRoute, headers Middleware), nfs-subdir-external-provisioner `v4.0.2`, marketplace `AppDefinition` settings (`generate`, `type: text`), `yq` v4 / `kubeconform` / `flux build` for verification.

**Spec:** `docs/superpowers/specs/2026-12-02-factory8-deploy-catchup-design.md`

## Global Constraints

- Scope: `apps/factory8/**`, `renovate.json5` (one entry). No change to factory8 itself, no image publishing (#349 gap 1 stays out).
- Two namespaces, no root `namespace:` anywhere: control plane `factory8`, data plane `factory8-sandboxes`; every resource carries an explicit `metadata.namespace`; generated ConfigMaps get theirs from the name-regex patches in `base/kustomization.yaml` (pre-hash names: `factory8.*`, `postgres.*` → `factory8`; `viewer.*`, `inbox.*` → `factory8-sandboxes`).
- Hosts: `Host(\`factory8-sessions.${BASE_DOMAIN:=libre.pod}\`)` and `Host(\`factory8-inbox.${BASE_DOMAIN:=libre.pod}\`)`. After `kustomize build`, the only `${…}` tokens in the render are `${BASE_DOMAIN:=libre.pod}` and `${BASE_DOMAIN}` (the existing SSOClient).
- No settings value reaches a manifest through Flux `${VAR}` substitution or `substituteFrom`. Settings ride OpenBao + ESO (`ClusterSecretStore openbao`, mount `apps`).
- No image tag in base; tags only in `overlays/librepod/kustomization.yaml` `images:`. Every `ghcr.io/factory8/*` tag equals `spec.version`: `"0.2.0"` (worker, inbox, the sandbox tag inside the `FACTORY8_IMAGES` default).
- Pinned third-party images: `ghcr.io/kenn-io/agentsview` `newTag: "0.47.0"`, `digest: sha256:5890415a43dfb9314a95ee3eb9f425af61ec4772b458f031b4e4dfa4def61ccc`; `busybox` `newTag: "1.37.0"`, `digest: sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec`; `curlimages/curl` `newTag: "8.23.0"`.
- Labels (the app skill's form, not upstream's `app:`): `app.kubernetes.io/name: factory8` and `app.kubernetes.io/component: <viewer|inbox>` hardcoded on each new Deployment's selector, pod template and Service selector; no `labels:`/`namespace:` transformers inside Components.
- Non-secret env in a `.env` + `configMapGenerator` + `envFrom`; secrets via `secretKeyRef`; no literal `value:` env anywhere; `imagePullPolicy: IfNotPresent` on every new container.
- Inline shell is braceless (`$VAR`, never `${VAR}`): Flux rewrites `${…}` in all manifest content.
- `automountServiceAccountToken: false` on the viewer and inbox pods. The renderer's Role is exactly one rule — `apiGroups: [traefik.io]`, `resources: [middlewares]`, `verbs: [patch, create]` — in `factory8-sandboxes`.
- Viewer route: `web` + `websecure`, middlewares in order `oauth2-errors` (ns `oauth2-proxy`), `oauth2-forwardauth` (ns `oauth2-proxy`), `factory8-viewer-token`. Inbox route: `websecure` only, no middleware.
- Settings: `FACTORY8_VIEWER_TOKEN` is `sensitive: true`, `generate.length: 64`. The inbox token is Collie's: `apps/collie` property `FACTORY8_INBOX_TOKEN`. The worker's `FACTORY8_BANDS`/`FACTORY8_PLUGIN` refs stay `optional: true`; the shared worker stays at `replicas: 1`.
- `dependsOn` gains `oauth2-proxy`; Collie is `dependencies.required` text only, never a gate.
- Public repo: no personal hosts, IPs or domains in any file, comment, commit or PR — `<base-domain>` everywhere (CLAUDE.md). Non-interactive shell only (`cp -f`, `rm -rf`, …). Never merge; never push to `master`.

## Builder's calls (the spec left these open; overrule freely)

- Component file names: viewer = `kustomization.yaml`, `viewer.env`, `deployment.yaml`, `service.yaml`, `rbac.yaml`, `externalsecret-viewer.yaml`; inbox = `kustomization.yaml`, `inbox.env`, `deployment.yaml`, `service.yaml`, `externalsecret-inbox.yaml`. Overlay routes in their own files, `ingressroute-viewer.yaml` and `ingressroute-inbox.yaml` (the existing `ingressroute.yaml` stays the Temporal UI's).
- The inbox's ExternalSecret is named `factory8-inbox-settings` (this app's `<x>-settings` pattern, like `factory8-sandbox-settings`), not upstream's `factory8-inbox`.
- The renderer's projected volume is named `middleware-token`.
- New settings-item copy the spec doesn't fix: labels `Plugin repository`, `Ship-flow bands`, `Session viewer token`; the viewer-token description "Bearer token the session viewer requires after SSO. Generated once per install; Traefik adds it for signed-in users." New items sit after `FACTORY8_REVIEW_MODEL`, in the order `FACTORY8_PLUGIN`, `FACTORY8_BANDS`, `FACTORY8_VIEWER_TOKEN`. `AuthProxy` joins the hard dependencies after `SSOProvider`; `Collie` is last, under the soft-dependency comment.
- Spec §11.5 (the launch tile points at a host no route serves) is folded in as Task 7 — one annotation, independently rejectable.
- `flux build … --dry-run` in the workflow's exact form exits 1 under flux 2.9.6 (`dry-run mode requires a kustomization file`; CI hides it with `|| true`). The gate below feeds the release template through `--kustomization-file`, which does render and substitute.

## Render check (every task's test)

From the repo root, inside `nix-shell shell.nix` (CI's tools; if `kustomize`/`yq`/`kubeconform`/`flux` are already on PATH, run the inner commands directly):

```bash
kustomize build apps/factory8/overlays/librepod > /tmp/f8.yaml && kubeconform -strict -ignore-missing-schemas -summary \
  -schema-location default \
  -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" /tmp/f8.yaml
```

Expected: `Summary: N resources found in 1 file - Valid: N-1, Invalid: 0, Errors: 0, Skipped: 1` (the skipped one is the `SSOClient` CRD; today N = 18; after the last task N = 33). Each task's assertion block is a script — save it as `/tmp/f8-check.sh` with these first lines and run `bash /tmp/f8-check.sh` (pasted into an interactive shell, a failing bare `[ … ]` would not stop the block):

```bash
set -euo pipefail
ck() { local got; got=$(yq "$2" /tmp/f8.yaml); [ "$got" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: got [$got], want [$3]"; exit 1; }; }
V='select(.kind=="Deployment" and .metadata.name=="factory8-viewer")'
I='select(.kind=="Deployment" and .metadata.name=="factory8-inbox")'
```

Filters are shell-single-quoted with yq's strings in double quotes (yq takes no single-quoted strings, and has no `startswith`/`index`/`add`); the selectors `$V`/`$I` are spliced in double quotes. Every `ok` is printed; the first `FAIL` names what was got versus wanted. Negative assertions are written `if grep -q …; then echo 'FAIL …'; exit 1; fi`, never `! grep …`: under `set -e` an inverted command never triggers errexit, so a `!` line cannot fail a script it does not end. Order-dependent lists are compared after `LC_ALL=C sort`: kustomize's default sort is by kind, then namespace/name, not `resources:` order.

## Review Focus

1. A user clears `FACTORY8_PLUGIN` or `FACTORY8_BANDS` in the settings dialog → the worker still starts (the basic issue→PR flow needs neither); only `f8 run --flow ship` fails, with upstream's own error. Pinned in Task 6: both refs are `optional: true`.
2. Reinstall over an installed 0.1.0 that had `FACTORY8_PLUGIN`/`FACTORY8_BANDS` as hand-added custom variables → the stored values are kept and claimed by the new items (no duplicate custom variable). Pinned in Task 6: the item names are exactly those two keys, in the settings-items assertion.
3. The shipped `FACTORY8_BANDS` default → must satisfy `shipConfig()` (six bands, each with a model, `implement` a non-empty list), or every `ship` run fails on a fresh install. Pinned in Task 6: the default parses and validates with `jq`.
4. A cluster without Collie → the inbox never starts unauthenticated (fail closed) while the rest of the app converges. Pinned in Task 4: the inbox token ref has no `optional: true`.
5. The renderer's apply fails (API briefly unreachable, a rejected manifest) or someone deletes the Middleware → the loop keeps going and the Middleware is back within 30 s; the viewer never serves without its token. Pinned in Task 3: the loop's `|| echo … retrying` precedes `sleep 30` inside `while :;`, and the live check in Task 9.

---

### Task 1: Workspace StorageClass, sessions PVC, PVC delete for the worker

**Files:**
- Create: `apps/factory8/components/factory8-sandboxes/sessions.yaml`
- Modify: `apps/factory8/components/factory8-sandboxes/rbac.yaml:1-2` (header), `:14` (PVC verbs)
- Modify: `apps/factory8/components/factory8-sandboxes/namespace.yaml:1-2` (header — the install now also ships the sessions PVC and the workspace StorageClass)
- Modify: `apps/factory8/components/factory8-sandboxes/kustomization.yaml` (`resources:` += `sessions.yaml`)
- Modify: `apps/factory8/overlays/librepod/patch-storage-class.yaml` (becomes two documents)
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml:27-30` (the storage patch loses its `target:`)

**Interfaces:**
- Consumes: nothing new.
- Produces: cluster-scoped StorageClass `factory8-workspace`; PVC `factory8-sessions` (ns `factory8-sandboxes`, `nfs-client`, RWX, 20Gi) — mounted by Tasks 2 and 4; Role `factory8-worker` with PVC verbs `[create, get, delete]`.

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
ck "worker Role may delete PVCs" 'select(.kind=="Role" and .metadata.name=="factory8-worker") | .rules[] | select(.resources[0] == "persistentvolumeclaims") | .verbs | join(",")' 'create,get,delete'
ck "worker Role still has exactly two rules" 'select(.kind=="Role" and .metadata.name=="factory8-worker") | .rules | length | tostring' '2'
ck "StorageClass factory8-workspace" 'select(.kind=="StorageClass") | .metadata.name + " " + .provisioner + " " + .reclaimPolicy + " " + (.parameters | to_entries | map(.key + "=" + .value) | join(","))' 'factory8-workspace k8s-sigs.io/nfs-subdir-external-provisioner Delete onDelete=delete'
ck "PVC factory8-sessions" 'select(.kind=="PersistentVolumeClaim" and .metadata.name=="factory8-sessions") | .metadata.namespace + " " + .spec.storageClassName + " " + .spec.accessModes[0] + " " + .spec.resources.requests.storage' 'factory8-sandboxes nfs-client ReadWriteMany 20Gi'
ck "postgres PVC still on nfs-client" 'select(.kind=="PersistentVolumeClaim" and .metadata.name=="postgres") | .metadata.namespace + " " + .spec.storageClassName' 'factory8 nfs-client'
if grep -q storageClassName apps/factory8/components/factory8-sandboxes/sessions.yaml; then echo 'FAIL storageClassName in sessions.yaml'; exit 1; fi
```

- [ ] **Step 2: Run it** — Expected: FAIL on the first assertion (`got [create,get]`); the StorageClass/PVC assertions find nothing.
- [ ] **Step 3: Implement.** `sessions.yaml` = two documents ported from upstream `deploy/sessions.yaml`: StorageClass `factory8-workspace` (`provisioner: k8s-sigs.io/nfs-subdir-external-provisioner`, `reclaimPolicy: Delete`, `parameters: {onDelete: delete}` and nothing else — keep upstream's comment that the provisioner's v4.0.2 deletes only a folder at the export's root, so no `pathPattern`); PVC `factory8-sessions` in `factory8-sandboxes`, `accessModes: [ReadWriteMany]`, `requests.storage: 20Gi`, no `storageClassName` (the overlay patches it). `rbac.yaml`: PVC verbs `[create, get, delete]`; header comment says create/get/delete the step pods and their PVCs. `patch-storage-class.yaml`: two documents, `postgres` (with `namespace: factory8`) and `factory8-sessions` (with `namespace: factory8-sandboxes`), each `storageClassName: nfs-client` — the namespace is what tells the two PVCs apart in a multi-doc patch, which kustomize refuses a `target:` on (as `apps/firefly-iii` notes). The `patches:` entry in the overlay keeps only `- path: ./patch-storage-class.yaml`.
- [ ] **Step 4: Run the test** — Expected: all `ok`, render check `Valid: 19`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/components/factory8-sandboxes apps/factory8/overlays/librepod/patch-storage-class.yaml apps/factory8/overlays/librepod/kustomization.yaml
git commit -m "feat(factory8): workspace StorageClass, sessions PVC, PVC delete for the worker"
```

### Task 2: The session viewer Component (agentsview + link farm)

**Files:**
- Create: `apps/factory8/components/factory8-viewer/{kustomization.yaml,viewer.env,deployment.yaml,service.yaml,externalsecret-viewer.yaml}`
- Modify: `apps/factory8/base/kustomization.yaml` (`components:` += `../components/factory8-viewer`; ConfigMap namespace patch for `viewer.*` → `factory8-sandboxes`, with the comment above the patches extended to name the viewer's and inbox's ConfigMaps)
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml` (`images:` += agentsview, busybox)
- Modify: `renovate.json5` (`ghcr.io/kenn-io/agentsview` joins the disabled docker list)

**Interfaces:**
- Consumes: PVC `factory8-sessions` (Task 1).
- Produces: Secret `factory8-viewer` key `token` (ExternalSecret `factory8-viewer-settings`, ns `factory8-sandboxes`); Service `factory8-viewer` port `http` 80 → `http` 8080; generated ConfigMap `viewer`; label `app.kubernetes.io/component: viewer`. Deployment `factory8-viewer` with containers `viewer`, `farm` (Task 3 appends `middleware`) and `automountServiceAccountToken: false`.

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
VS='select(.kind=="Service" and .metadata.name=="factory8-viewer")'
ck "viewer Deployment ns/replicas" "$V"' | .metadata.namespace + " " + (.spec.replicas | tostring)' 'factory8-sandboxes 1'
ck "viewer selector" "$V"' | .spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | sort | join(",")' 'app.kubernetes.io/component=viewer,app.kubernetes.io/name=factory8'
ck "viewer pod labels" "$V"' | .spec.template.metadata.labels | to_entries | map(.key + "=" + .value) | sort | join(",")' 'app.kubernetes.io/component=viewer,app.kubernetes.io/name=factory8'
ck "viewer Service selector + port" "$VS"' | .metadata.namespace + " " + (.spec.selector | to_entries | map(.key + "=" + .value) | sort | join(",")) + " " + .spec.ports[0].name + ":" + (.spec.ports[0].port | tostring) + "->" + .spec.ports[0].targetPort' 'factory8-sandboxes app.kubernetes.io/component=viewer,app.kubernetes.io/name=factory8 http:80->http'
ck "viewer pod mounts no SA token" "$V"' | .spec.template.spec.automountServiceAccountToken' 'false'
ck "viewer containers in order" "$V"' | .spec.template.spec.containers | map(.name) | join(",")' 'viewer,farm'
ck "farm-dir init container image" "$V"' | .spec.template.spec.initContainers | map(.image) | join(",")' 'busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
ck "farm sidecar image" "$V"' | .spec.template.spec.containers | map(.image) | .[1]' 'busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
ck "viewer image pinned by digest" "$V"' | .spec.template.spec.containers | map(.image) | .[0]' 'ghcr.io/kenn-io/agentsview:0.47.0@sha256:5890415a43dfb9314a95ee3eb9f425af61ec4772b458f031b4e4dfa4def61ccc'
ck "viewer port" "$V"' | .spec.template.spec.containers[0].ports[0] | .name + ":" + (.containerPort | tostring)' 'http:8080'
ck "viewer ConfigMap namespaced" 'select(.kind=="ConfigMap" and (.metadata.name | test("^viewer"))) | .metadata.namespace + " " + (.data | to_entries | map(.key + "=" + .value) | sort | join(","))' 'factory8-sandboxes AGENTSVIEW_DISABLE_UPDATE_CHECK=1,AGENTSVIEW_TELEMETRY_ENABLED=0,CLAUDE_PROJECTS_DIR=/farm/.claude/projects'
ck "viewer envFrom is the viewer ConfigMap" "$V"' | .spec.template.spec.containers[0].envFrom[0].configMapRef.name' "$(yq 'select(.kind=="ConfigMap" and (.metadata.name | test("^viewer"))) | .metadata.name' /tmp/f8.yaml)"
ck "viewer token env" "$V"' | .spec.template.spec.containers[0].env[0] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key + " optional=" + (.valueFrom.secretKeyRef.optional // false | tostring)' 'AGENTSVIEW_AUTH_TOKEN=factory8-viewer/token optional=false'
ck "farm token env" "$V"' | .spec.template.spec.containers[1].env[0] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key' 'TOKEN=factory8-viewer/token'
ck "no literal env values in the viewer containers" "$V"' | .spec.template.spec.containers | map(.env // [] | map(select(.value != null)) | length) | join(",")' '0,0'
ck "viewer mounts" "$V"' | .spec.template.spec.containers[0].volumeMounts | map(.name + "@" + .mountPath + "/ro=" + (.readOnly // false | tostring)) | join(",")' 'sessions@/sessions/ro=true,farm@/farm/ro=true,data@/data/ro=false'
ck "farm mounts" "$V"' | .spec.template.spec.containers[1].volumeMounts | map(.name + "@" + .mountPath + "/ro=" + (.readOnly // false | tostring)) | join(",")' 'sessions@/sessions/ro=true,farm@/farm/ro=false'
ck "init container mounts farm only" "$V"' | .spec.template.spec.initContainers | map(.name + "=" + (.volumeMounts | map(.name) | join("+"))) | join(",")' 'farm-dir=farm'
ck "viewer volumes" "$V"' | .spec.template.spec.volumes | map(.name + ":" + (if .persistentVolumeClaim then "pvc/" + .persistentVolumeClaim.claimName + "/ro=" + (.persistentVolumeClaim.readOnly // false | tostring) else (. | keys - ["name"] | join("+")) end)) | join(",")' 'farm:emptyDir,data:emptyDir,sessions:pvc/factory8-sessions/ro=true'
yq "$V"' | .spec.template.spec.containers[1].args[0]' /tmp/f8.yaml > /tmp/f8-farm.sh
grep -q 'cut -d/ -f3' /tmp/f8-farm.sh || { echo 'FAIL farm loop lacks the step cut'; exit 1; }
grep -q '/api/v1/sync' /tmp/f8-farm.sh || { echo 'FAIL farm loop lacks the sync call'; exit 1; }
if grep -q '\${' /tmp/f8-farm.sh; then echo 'FAIL brace expansion in farm loop'; exit 1; fi
d=/sessions/k3x9qa-build/projects/https_github_com_o_r/; [ "$(echo "$d" | cut -d/ -f3)" = k3x9qa-build ]
ck "viewer ExternalSecret" 'select(.kind=="ExternalSecret" and .metadata.name=="factory8-viewer-settings") | .metadata.namespace + " " + .spec.target.name + " " + .spec.data[0].secretKey + "<-" + .spec.data[0].remoteRef.key + "/" + .spec.data[0].remoteRef.property' 'factory8-sandboxes factory8-viewer token<-apps/factory8/FACTORY8_VIEWER_TOKEN'
grep -q '"ghcr.io/kenn-io/agentsview"' renovate.json5
```

- [ ] **Step 2: Run it** — Expected: FAIL on the first assertion (no `factory8-viewer` Deployment).
- [ ] **Step 3: Implement.** Component `kind: Component` with `configMapGenerator` `viewer` from `viewer.env` (`CLAUDE_PROJECTS_DIR=/farm/.claude/projects`, `AGENTSVIEW_TELEMETRY_ENABLED=0`, `AGENTSVIEW_DISABLE_UPDATE_CHECK=1`) and `resources:` `externalsecret-viewer.yaml`, `deployment.yaml`, `service.yaml`. ExternalSecret `factory8-viewer-settings` mirrors `components/factory8-sandboxes/externalsecret-sandbox.yaml`: ns `factory8-sandboxes`, `refreshInterval: 5m`, `ClusterSecretStore openbao`, `target.name: factory8-viewer`, `data:` `token` ← `apps/factory8` / `FACTORY8_VIEWER_TOKEN`. Service per the skill (`type: ClusterIP`, both label pairs, `http` 80 → `http`). Deployment `factory8-viewer`: `replicas: 1`, both label pairs on selector and template, `automountServiceAccountToken: false`, three containers as upstream `deploy/viewer.yaml` — init `farm-dir` (`busybox`, `command: [mkdir, -p, /farm/.claude/projects]`, mounts `farm`), `viewer` (agentsview, `envFrom` the ConfigMap, `AGENTSVIEW_AUTH_TOKEN` from `factory8-viewer`/`token`, mounts `sessions` ro, `farm` ro, `data` rw), `farm` (`busybox`, `TOKEN` from the same Secret key) — and volumes `farm` emptyDir, `data` emptyDir, `sessions` = PVC `factory8-sessions` `readOnly: true`. The farm loop is upstream's with the two parameter expansions ported braceless (exact copy):

```sh
while :; do
  for d in /sessions/*/projects/*/; do
    [ -d "$d" ] || continue
    step=$(echo "$d" | cut -d/ -f3)
    [ -L "/farm/.claude/projects/$step" ] || ln -s "$d" "/farm/.claude/projects/$step"
  done
  for l in /farm/.claude/projects/*; do [ -e "$l" ] || rm -f "$l"; done
  wget -q -O /dev/null --header "Authorization: Bearer $TOKEN" --post-data '' http://127.0.0.1:8080/api/v1/sync || true
  sleep 30
done
```

Base: add the component to `components:` and one more `patches:` entry — `target: {kind: ConfigMap, name: viewer.*}` → `op: add /metadata/namespace factory8-sandboxes` — same shape as the two existing ones. Overlay `images:`: agentsview and busybox at the pinned tags/digests above, with a comment that agentsview is a contract (digest-pinned, Renovate-disabled, bump by hand). `renovate.json5`: `"ghcr.io/kenn-io/agentsview",` after `"ghcr.io/immich-app/postgres",` in the disabled docker list, with a comment that the farm sidecar's `/api/v1/sync` call and the `AGENTSVIEW_*` names are a contract with the pinned version.
- [ ] **Step 4: Run the test** — Expected: all `ok`, render check `Valid: 23`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/components/factory8-viewer apps/factory8/base/kustomization.yaml apps/factory8/overlays/librepod/kustomization.yaml renovate.json5
git commit -m "feat(factory8): session viewer component (agentsview + link farm)" -m "Also disables Renovate for agentsview: the farm sidecar's sync call and env names are a contract with the pinned version."
```

### Task 3: The token renderer — ServiceAccount, Role, sidecar

**Files:**
- Create: `apps/factory8/components/factory8-viewer/rbac.yaml`
- Modify: `apps/factory8/components/factory8-viewer/kustomization.yaml` (`resources:` += `rbac.yaml`), `deployment.yaml` (`serviceAccountName`, the `middleware` container, the `middleware-token` volume)
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml` (`images:` += `curlimages/curl` `"8.23.0"`)

**Interfaces:**
- Consumes: Secret `factory8-viewer` key `token` (Task 2).
- Produces: ServiceAccount/Role/RoleBinding `factory8-viewer-middleware` (ns `factory8-sandboxes`); at run time, Middleware `factory8-viewer-token` (ns `factory8-sandboxes`, `headers.customRequestHeaders.Authorization: "Bearer <token>"`) — referenced by Task 5's viewer route.

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
ck "viewer containers in order" "$V"' | .spec.template.spec.containers | map(.name) | join(",")' 'viewer,farm,middleware'
ck "renderer SA" 'select(.kind=="ServiceAccount" and .metadata.name=="factory8-viewer-middleware") | .metadata.namespace' 'factory8-sandboxes'
ck "viewer uses the renderer SA" "$V"' | .spec.template.spec.serviceAccountName' 'factory8-viewer-middleware'
ck "viewer pod mounts no SA token" "$V"' | .spec.template.spec.automountServiceAccountToken' 'false'
ck "renderer Role" 'select(.kind=="Role" and .metadata.name=="factory8-viewer-middleware") | .rules as $r | .metadata.namespace + " " + (($r | length) | tostring) + ":" + $r[0].apiGroups[0] + "/" + $r[0].resources[0] + "/" + ($r[0].verbs | join(","))' 'factory8-sandboxes 1:traefik.io/middlewares/patch,create'
ck "renderer RoleBinding" 'select(.kind=="RoleBinding" and .metadata.name=="factory8-viewer-middleware") | .metadata.namespace + " " + .roleRef.kind + "/" + .roleRef.name + " <- " + .subjects[0].kind + "/" + .subjects[0].name + "@" + .subjects[0].namespace' 'factory8-sandboxes Role/factory8-viewer-middleware <- ServiceAccount/factory8-viewer-middleware@factory8-sandboxes'
ck "renderer image" "$V"' | .spec.template.spec.containers[2].image' 'curlimages/curl:8.23.0'
ck "renderer token env" "$V"' | .spec.template.spec.containers[2].env[0] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key + " optional=" + (.valueFrom.secretKeyRef.optional // false | tostring)' 'TOKEN=factory8-viewer/token optional=false'
ck "every mount in the pod, by container" "$V"' | .spec.template.spec.containers | map(.name + "=" + (.volumeMounts | map(.name + "@" + .mountPath + "/ro=" + (.readOnly // false | tostring)) | join("+"))) | join(",")' 'viewer=sessions@/sessions/ro=true+farm@/farm/ro=true+data@/data/ro=false,farm=sessions@/sessions/ro=true+farm@/farm/ro=false,middleware=middleware-token@/var/run/secrets/kubernetes.io/serviceaccount/ro=true'
ck "no literal env values in the viewer containers" "$V"' | .spec.template.spec.containers | map(.env // [] | map(select(.value != null)) | length) | join(",")' '0,0,0'
ck "viewer volumes" "$V"' | .spec.template.spec.volumes | map(.name + ":" + (if .persistentVolumeClaim then "pvc/" + .persistentVolumeClaim.claimName + "/ro=" + (.persistentVolumeClaim.readOnly // false | tostring) else (. | keys - ["name"] | join("+")) end)) | join(",")' 'farm:emptyDir,data:emptyDir,sessions:pvc/factory8-sessions/ro=true,middleware-token:projected'
ck "projected source kinds" "$V"' | .spec.template.spec.volumes | map(select(.name=="middleware-token")) | .[0].projected.sources | map(keys[0]) | join(",")' 'serviceAccountToken,configMap,downwardAPI'
ck "projected token path and expiry" "$V"' | .spec.template.spec.volumes | map(select(.name=="middleware-token")) | .[0].projected.sources[0].serviceAccountToken | .path + ":" + (.expirationSeconds | tostring)' 'token:3600'
ck "projected CA and namespace" "$V"' | .spec.template.spec.volumes | map(select(.name=="middleware-token")) | .[0].projected | .sources[1].configMap.name + " " + .sources[2].downwardAPI.items[0].fieldRef.fieldPath' 'kube-root-ca.crt metadata.namespace'
yq "$V"' | .spec.template.spec.containers[2].args[0]' /tmp/f8.yaml > /tmp/f8-renderer.sh
for pat in '^SA=/var/run/secrets/kubernetes.io/serviceaccount$' 'application/apply-patch\+yaml' 'fieldManager=factory8-viewer&force=true' 'namespaces/factory8-sandboxes/middlewares/factory8-viewer-token' 'apply failed; retrying'"'"'$' '^ *sleep 30$'; do grep -Eq "$pat" /tmp/f8-renderer.sh || { echo "FAIL renderer loop lacks: $pat"; exit 1; }; done
if grep -q '\${' /tmp/f8-renderer.sh; then echo 'FAIL brace/parameter expansion in renderer loop'; exit 1; fi
TOKEN=0123deadbeef; grep '^ *printf ' /tmp/f8-renderer.sh | sed 's/^ *//' | TOKEN="$TOKEN" sh > /tmp/f8-mw.yaml
if ! grep -q 'Authorization: "Bearer 0123deadbeef"' /tmp/f8-mw.yaml; then echo 'FAIL rendered Middleware lacks the bearer header'; exit 1; fi
if ! kubeconform -strict -summary -schema-location default -schema-location https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/traefik.io/middleware_v1alpha1.json /tmp/f8-mw.yaml > /tmp/f8-mw-valid.txt; then echo 'FAIL kubeconform on the rendered Middleware:'; cat /tmp/f8-mw-valid.txt; exit 1; fi
if ! grep -q 'Valid: 1, Invalid: 0' /tmp/f8-mw-valid.txt; then echo 'FAIL rendered Middleware is not Valid: 1, Invalid: 0:'; cat /tmp/f8-mw-valid.txt; exit 1; fi
```

- [ ] **Step 2: Run it** — Expected: FAIL on the first assertion (`got [viewer,farm]`).
- [ ] **Step 3: Implement.** `rbac.yaml`: ServiceAccount `factory8-viewer-middleware`; Role of the same name with exactly one rule — `apiGroups: [traefik.io]`, `resources: [middlewares]`, `verbs: [patch, create]`; RoleBinding of the same name binding that Role to that ServiceAccount, all in `factory8-sandboxes`. Deployment: `serviceAccountName: factory8-viewer-middleware` (`automountServiceAccountToken: false` stays — the pod-level flag only stops the *automatic* mount; the projected volume below is explicit). Third container `middleware` (`curlimages/curl`, `imagePullPolicy: IfNotPresent`, `command: [sh, -c]`, `TOKEN` from `factory8-viewer`/`token` non-optional so the pod waits until ESO has synced it) mounts the new projected volume `middleware-token` at `/var/run/secrets/kubernetes.io/serviceaccount` (readOnly) — this container only; the volume's sources are `serviceAccountToken: {path: token, expirationSeconds: 3600}`, the `kube-root-ca.crt` ConfigMap (`ca.crt`) and the namespace via the downward API. `args[0]` is the spec's loop, verbatim (exact copy):

```sh
SA=/var/run/secrets/kubernetes.io/serviceaccount
while :; do
  printf 'apiVersion: traefik.io/v1alpha1\nkind: Middleware\nmetadata:\n  name: factory8-viewer-token\n  namespace: factory8-sandboxes\nspec:\n  headers:\n    customRequestHeaders:\n      Authorization: "Bearer %s"\n' "$TOKEN" \
    | curl -sS --fail -o /dev/null --cacert "$SA/ca.crt" -H "Authorization: Bearer $(cat "$SA/token")" \
        -H 'Content-Type: application/apply-patch+yaml' -XPATCH \
        'https://kubernetes.default.svc/apis/traefik.io/v1alpha1/namespaces/factory8-sandboxes/middlewares/factory8-viewer-token?fieldManager=factory8-viewer&force=true' \
        --data-binary @- || echo 'apply failed; retrying'
  sleep 30
done
```

A successful apply prints nothing (`-o /dev/null`: the apply response echoes the stored object, token included); a failed apply logs and retries on the next tick; the container never exits. Flux never sees the Middleware (it is not in the Kustomization) and its own field manager means no conflict with Flux's applies. Header comment on the Deployment: why the sidecar exists (Traefik adds the header after SSO, so a signed-in user never sees a token form, while a direct call at the Service — from a sandbox — still needs it).
- [ ] **Step 4: Run the test** — Expected: all `ok`, render check `Valid: 26`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/components/factory8-viewer apps/factory8/overlays/librepod/kustomization.yaml
git commit -m "feat(factory8): render the viewer's token Middleware from a sidecar"
```

### Task 4: The Collie inbox Component

**Files:**
- Create: `apps/factory8/components/factory8-inbox/{kustomization.yaml,inbox.env,deployment.yaml,service.yaml,externalsecret-inbox.yaml}`
- Modify: `apps/factory8/base/kustomization.yaml` (`components:` += `../components/factory8-inbox`; ConfigMap namespace patch for `inbox.*` → `factory8-sandboxes`)
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml` (`images:` += `ghcr.io/factory8/inbox` `newTag: "0.2.0"`)

**Interfaces:**
- Consumes: PVC `factory8-sessions` (Task 1); Collie's settings entry `apps/collie` (property `FACTORY8_INBOX_TOKEN`, added by the user — Task 8 documents it).
- Produces: Secret `factory8-inbox` key `token` (ExternalSecret `factory8-inbox-settings`); Service `factory8-inbox` port `http` 80 → `http` 8080; generated ConfigMap `inbox`; label `app.kubernetes.io/component: inbox`.

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
IS='select(.kind=="Service" and .metadata.name=="factory8-inbox")'
ck "inbox Deployment ns/replicas/no-SA-token" "$I"' | .metadata.namespace + " " + (.spec.replicas | tostring) + " " + (.spec.template.spec.automountServiceAccountToken | tostring)' 'factory8-sandboxes 1 false'
ck "inbox selector" "$I"' | .spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | sort | join(",")' 'app.kubernetes.io/component=inbox,app.kubernetes.io/name=factory8'
ck "inbox pod labels" "$I"' | .spec.template.metadata.labels | to_entries | map(.key + "=" + .value) | sort | join(",")' 'app.kubernetes.io/component=inbox,app.kubernetes.io/name=factory8'
ck "inbox Service" "$IS"' | .metadata.namespace + " " + (.spec.selector | to_entries | map(.key + "=" + .value) | sort | join(",")) + " " + .spec.ports[0].name + ":" + (.spec.ports[0].port | tostring) + "->" + .spec.ports[0].targetPort' 'factory8-sandboxes app.kubernetes.io/component=inbox,app.kubernetes.io/name=factory8 http:80->http'
ck "inbox container" "$I"' | .spec.template.spec.containers[0] | .name + " " + .image + " " + .imagePullPolicy + " " + .ports[0].name + ":" + (.ports[0].containerPort | tostring)' 'inbox ghcr.io/factory8/inbox:0.2.0 IfNotPresent http:8080'
ck "inbox ConfigMap" 'select(.kind=="ConfigMap" and (.metadata.name | test("^inbox"))) | .metadata.namespace + " " + (.data | to_entries | map(.key + "=" + .value) | sort | join(","))' 'factory8-sandboxes FACTORY8_VIEWER_URL=https://factory8-sessions.${BASE_DOMAIN:=libre.pod},TEMPORAL_ADDRESS=temporal-frontend.factory8:7233'
ck "inbox envFrom is the inbox ConfigMap" "$I"' | .spec.template.spec.containers[0].envFrom[0].configMapRef.name' "$(yq 'select(.kind=="ConfigMap" and (.metadata.name | test("^inbox"))) | .metadata.name' /tmp/f8.yaml)"
ck "inbox token env fails closed" "$I"' | .spec.template.spec.containers[0].env[0] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key + " optional=" + (.valueFrom.secretKeyRef.optional // false | tostring)' 'FACTORY8_INBOX_TOKEN=factory8-inbox/token optional=false'
ck "inbox mounts" "$I"' | .spec.template.spec.containers | map(.name + "=" + (.volumeMounts | map(.name + "@" + .mountPath + "/ro=" + (.readOnly // false | tostring)) | join("+"))) | join(",")' 'inbox=sessions@/sessions/ro=true'
ck "inbox sessions volume" "$I"' | .spec.template.spec.volumes | map(.name + ":pvc/" + .persistentVolumeClaim.claimName + "/ro=" + (.persistentVolumeClaim.readOnly // false | tostring)) | join(",")' 'sessions:pvc/factory8-sessions/ro=true'
ck "no literal env values in the inbox pod" "$I"' | .spec.template.spec.containers | map(.env // [] | map(select(.value != null)) | length) | join(",")' '0'
ck "inbox ExternalSecret" 'select(.kind=="ExternalSecret" and .metadata.name=="factory8-inbox-settings") | .metadata.namespace + " " + .spec.target.name + " " + .spec.target.creationPolicy + " " + .spec.target.deletionPolicy + " " + .spec.data[0].secretKey + "<-" + .spec.data[0].remoteRef.key + "/" + .spec.data[0].remoteRef.property' 'factory8-sandboxes factory8-inbox Owner Retain token<-apps/collie/FACTORY8_INBOX_TOKEN'
[ "$(grep -o '\${[^}]*}' /tmp/f8.yaml | LC_ALL=C sort -u | paste -sd,)" = '${BASE_DOMAIN:=libre.pod},${BASE_DOMAIN}' ]
```

- [ ] **Step 2: Run it** — Expected: FAIL on the first assertion (no `factory8-inbox` Deployment).
- [ ] **Step 3: Implement.** Component `kind: Component` with `configMapGenerator` `inbox` from `inbox.env` — `TEMPORAL_ADDRESS=temporal-frontend.factory8:7233` (cross-namespace on purpose: the inbox is a data-plane workload, Temporal is in `factory8`) and `FACTORY8_VIEWER_URL=https://factory8-sessions.${BASE_DOMAIN:=libre.pod}` (substituted in ConfigMap data) — and `resources:` `externalsecret-inbox.yaml`, `deployment.yaml`, `service.yaml`. ExternalSecret `factory8-inbox-settings` as upstream: ns `factory8-sandboxes`, `refreshInterval: 5m`, `ClusterSecretStore openbao`, `target: {name: factory8-inbox, creationPolicy: Owner, deletionPolicy: Retain}`, `data:` `token` ← `apps/collie` / `FACTORY8_INBOX_TOKEN`. Deployment `factory8-inbox`: `replicas: 1`, both label pairs (`component: inbox`), `automountServiceAccountToken: false`, one container `inbox` (image `ghcr.io/factory8/inbox`, no tag; port `http` 8080; `envFrom` the ConfigMap; `FACTORY8_INBOX_TOKEN` from `factory8-inbox`/`token` **non-optional** — fail closed; `sessions` = PVC `factory8-sessions` readOnly at `/sessions`, for the ask's link to the viewer). Service per the skill. Base: component + `inbox.*` ConfigMap namespace patch (same shape as the others).
- [ ] **Step 4: Run the test** — Expected: all `ok`, render check `Valid: 30`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/components/factory8-inbox apps/factory8/base/kustomization.yaml apps/factory8/overlays/librepod/kustomization.yaml
git commit -m "feat(factory8): Collie inbox component"
```

### Task 5: The viewer and inbox IngressRoutes

**Files:**
- Create: `apps/factory8/overlays/librepod/ingressroute-viewer.yaml`, `apps/factory8/overlays/librepod/ingressroute-inbox.yaml`
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml` (`resources:` += both, after `ingressroute.yaml`)

**Interfaces:**
- Consumes: Service `factory8-viewer:80` and `factory8-inbox:80` (Tasks 2, 4); Middleware `factory8-viewer-token` (Task 3, created at run time in the route's own namespace).
- Produces: the hosts `factory8-sessions.<base-domain>` (SSO + token) and `factory8-inbox.<base-domain>` (Collie's token only).

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
R='select(.kind=="IngressRoute" and .metadata.name=="factory8-viewer")'
ck "viewer route" "$R"' | .metadata.namespace + " " + (.spec.entryPoints | join(",")) + " " + .spec.routes[0].match + " p=" + (.spec.routes[0].priority | tostring) + " mw=" + ([.spec.routes[0].middlewares[] | .name + "@" + (.namespace // "")] | join(",")) + " svc=" + .spec.routes[0].services[0].name + ":" + (.spec.routes[0].services[0].port | tostring)' 'factory8-sandboxes web,websecure Host(`factory8-sessions.${BASE_DOMAIN:=libre.pod}`) p=1 mw=oauth2-errors@oauth2-proxy,oauth2-forwardauth@oauth2-proxy,factory8-viewer-token@ svc=factory8-viewer:80'
ck "viewer route has no launch annotation" "$R"' | .metadata.annotations["librepod.org/launch"] // "none"' 'none'
R='select(.kind=="IngressRoute" and .metadata.name=="factory8-inbox")'
ck "inbox route" "$R"' | .metadata.namespace + " " + (.spec.entryPoints | join(",")) + " " + .spec.routes[0].match + " p=" + (.spec.routes[0].priority | tostring) + " mw=" + ((.spec.routes[0].middlewares // []) | length | tostring) + " svc=" + .spec.routes[0].services[0].name + ":" + (.spec.routes[0].services[0].port | tostring)' 'factory8-sandboxes websecure Host(`factory8-inbox.${BASE_DOMAIN:=libre.pod}`) p=1 mw=0 svc=factory8-inbox:80'
ck "inbox route has no launch annotation" "$R"' | .metadata.annotations["librepod.org/launch"] // "none"' 'none'
[ "$(yq 'select(.kind=="IngressRoute") | .metadata.namespace + "/" + .metadata.name' /tmp/f8.yaml | grep -v '^---$' | LC_ALL=C sort | paste -sd,)" = 'factory8-sandboxes/factory8-inbox,factory8-sandboxes/factory8-viewer,factory8/temporal-web' ]
```

- [ ] **Step 2: Run it** — Expected: FAIL on the first assertion.
- [ ] **Step 3: Implement.** Two IngressRoutes in the skill's form: viewer `factory8-viewer` (ns `factory8-sandboxes`, `entryPoints: [web, websecure]`, one Rule `Host(\`factory8-sessions.${BASE_DOMAIN:=libre.pod}\`)`, `priority: 1`, middlewares `oauth2-errors` ns `oauth2-proxy`, `oauth2-forwardauth` ns `oauth2-proxy`, then `factory8-viewer-token` with no namespace — its order after the two SSO middlewares is load-bearing; service `factory8-viewer` port 80). Inbox `factory8-inbox` (`entryPoints: [websecure]` only — the token never crosses plain HTTP, not even to a redirect; one Rule `Host(\`factory8-inbox.${BASE_DOMAIN:=libre.pod}\`)`, `priority: 1`, no middlewares; service `factory8-inbox` port 80). Neither carries a `librepod.org/launch` annotation: the marketplace's launch lookup reads IngressRoutes in the app's own namespace only, and a `"false"` there would remove the app's whole launch tile.
- [ ] **Step 4: Run the test** — Expected: all `ok`, render check `Valid: 32`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/overlays/librepod
git commit -m "feat(factory8): viewer and inbox IngressRoutes"
```

### Task 6: Settings, dependencies, worker comment, version 0.2.0

**Files:**
- Modify: `apps/factory8/metadata.yaml` (description, `version`, the `settings:` comment and items, `dependencies.required`, `templates.release` `dependsOn`)
- Modify: `apps/factory8/base/deployment.yaml:45-48` (the comment over the two optional refs)
- Modify: `apps/factory8/overlays/librepod/kustomization.yaml` (worker `newTag: "0.2.0"`; the `TODO(registry)` comment rewritten)

**Interfaces:**
- Consumes: Secret `factory8-viewer`/`token` ← item `FACTORY8_VIEWER_TOKEN` (Task 2).
- Produces: settings items `FACTORY8_PLUGIN`, `FACTORY8_BANDS`, `FACTORY8_VIEWER_TOKEN`; `spec.version: "0.2.0"`.

- [ ] **Step 1: Write the failing test** — on `apps/factory8/metadata.yaml` (single document; the templates are block scalars), with its own helper:

```bash
set -euo pipefail
M=apps/factory8/metadata.yaml
mk() { local got; got=$(yq "$2" "${4:-$M}"); [ "$got" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: got [$got], want [$3]"; exit 1; }; }   # 4th arg: another file than $M
mk "version" '.spec.version' '0.2.0'
mk "settings item names, in dialog order" '.spec.settings.items | map(.name) | join(",")' 'DB_PASSWORD,GH_TOKEN,ANTHROPIC_BASE_URL,ANTHROPIC_AUTH_TOKEN,FACTORY8_IMAGES,FACTORY8_MODEL,FACTORY8_REVIEW_MODEL,FACTORY8_PLUGIN,FACTORY8_BANDS,FACTORY8_VIEWER_TOKEN'
mk "review model description" '.spec.settings.items[] | select(.name=="FACTORY8_REVIEW_MODEL") | .description' 'LiteLLM model name the reviewer agents use.'
mk "sandbox image default follows spec.version" '.spec.settings.items[] | select(.name=="FACTORY8_IMAGES") | .default' '{"https://github.com/factory8/factory8": "ghcr.io/factory8/sandbox:0.2.0"}'
mk "FACTORY8_PLUGIN item" '.spec.settings.items[] | select(.name=="FACTORY8_PLUGIN") | .label + " " + .type + " required=" + (.required // false | tostring) + " default=" + .default' 'Plugin repository string required=false default=https://github.com/factory8/factory8'
mk "FACTORY8_PLUGIN description" '.spec.settings.items[] | select(.name=="FACTORY8_PLUGIN") | .description' "Repository of the plugin whose skills the ship flow's steps load. The commit is pinned in the worker image."
mk "FACTORY8_BANDS item" '.spec.settings.items[] | select(.name=="FACTORY8_BANDS") | .label + " " + .type + " required=" + (.required // false | tostring)' 'Ship-flow bands text required=false'
mk "FACTORY8_BANDS description" '.spec.settings.items[] | select(.name=="FACTORY8_BANDS") | .description' "Model and effort per ship-flow band. Each band needs a model; keep them in step with the model settings above. The implement ladder is a list — the first entry is the first attempt."
mk "FACTORY8_BANDS default is upstream's six bands" '.spec.settings.items[] | select(.name=="FACTORY8_BANDS") | .default' '{"design": {"model": "glm-5.3", "effort": "high"}, "acceptance": {"model": "glm-5.3", "effort": "high"}, "implement": [{"model": "glm-5.3", "effort": "medium"}, {"model": "glm-5.3", "effort": "high"}], "review": {"model": "glm-5.3", "effort": "high"}, "diagnose": {"model": "glm-5.3", "effort": "high"}, "finish": {"model": "glm-5.3-flash"}}'
bands=$(yq '.spec.settings.items[] | select(.name=="FACTORY8_BANDS") | .default' "$M")
jq -e '(.design.model | length > 0) and (.acceptance.model | length > 0) and (.implement | type == "array" and length > 0) and (.review.model | length > 0) and (.diagnose.model | length > 0) and (.finish.model | length > 0) and ((keys | sort) == ["acceptance","design","diagnose","finish","implement","review"])' <<<"$bands" >/dev/null
mk "FACTORY8_VIEWER_TOKEN item" '.spec.settings.items[] | select(.name=="FACTORY8_VIEWER_TOKEN") | .label + " sensitive=" + (.sensitive | tostring) + " generate=" + (.generate.length | tostring) + " required=" + (.required // false | tostring)' 'Session viewer token sensitive=true generate=64 required=false'
mk "dependency kinds" '.spec.dependencies.required | map(.kind) | join(",")' 'IngressController,StorageClass,SSOProvider,AuthProxy,RuntimeClass,LLMGateway,Collie'
mk "AuthProxy text" '.spec.dependencies.required[] | select(.kind=="AuthProxy") | .description' 'oauth2-proxy (provided by oauth2-proxy app) — signs users into the session viewer at factory8-sessions.<base-domain>'
mk "Collie text" '.spec.dependencies.required[] | select(.kind=="Collie") | .description' "Collie (provided by collie app) — the inbox at factory8-inbox.<base-domain> answers only to Collie's FACTORY8_INBOX_TOKEN custom variable; add it to Collie's settings and the inbox starts"
mk "dependsOn" '.spec.templates.release | from_yaml | .spec.dependsOn | map(.name) | join(",")' 'traefik,storage,casdoor-sso-controller,oauth2-proxy'
mk "description names both hosts" '[.spec.description | test("factory8-sessions\\.<base-domain>"), .spec.description | test("factory8-inbox\\.<base-domain>")] | map(tostring) | join(",")' 'true,true'
K=apps/factory8/overlays/librepod/kustomization.yaml
mk "worker tag follows spec.version" '.images[] | select(.name=="ghcr.io/factory8/worker") | .newTag' '0.2.0' "$K"
mk "inbox tag follows spec.version" '.images[] | select(.name=="ghcr.io/factory8/inbox") | .newTag' '0.2.0' "$K"
if grep -q 'TODO(registry)' "$K"; then echo 'FAIL overlay comment: TODO(registry) still present'; exit 1; fi
grep -q 'spec.version' "$K" || { echo "FAIL overlay comment: does not name spec.version"; exit 1; }
grep -q '#349 gap 1' "$K" || { echo "FAIL overlay comment: does not name #349 gap 1"; exit 1; }
D=apps/factory8/base/deployment.yaml
[ "$(yq '[.spec.template.spec.containers[0].env[] | select(.name=="FACTORY8_BANDS" or .name=="FACTORY8_PLUGIN") | .name + "=" + (.valueFrom.secretKeyRef.optional | tostring)] | join(",")' "$D")" = 'FACTORY8_BANDS=true,FACTORY8_PLUGIN=true' ]
[ "$(yq '.spec.replicas' "$D")" = 1 ] || { echo "FAIL worker replicas"; exit 1; }
if grep -q 'as custom variables' "$D"; then echo 'FAIL worker comment: still says "as custom variables"'; exit 1; fi
```

- [ ] **Step 2: Run it** — Expected: FAIL on `version` (`got [0.1.0]`).
- [ ] **Step 3: Implement.** `version: "0.2.0"`. `FACTORY8_REVIEW_MODEL` description → `LiteLLM model name the reviewer agents use.` `FACTORY8_IMAGES` default → the `sandbox:0.2.0` form above. Three new items after `FACTORY8_REVIEW_MODEL`, with the labels, types, defaults and descriptions asserted above (`FACTORY8_PLUGIN`: `type: string`, default `https://github.com/factory8/factory8`; `FACTORY8_BANDS`: `type: text`, default = upstream's six-band JSON verbatim, single-quoted YAML scalar; `FACTORY8_VIEWER_TOKEN`: `sensitive: true`, `generate: {length: 64}`, no `required`, no `default`; description "Bearer token the session viewer requires after SSO. Generated once per install; Traefik adds it for signed-in users."). None has `required: true`. The comment above `settings:` ends: custom variables reach the worker only when it references them explicitly; the ship flow's settings are items below; the viewer token is read by the viewer's ExternalSecret (`components/factory8-viewer`), not by the worker. `dependencies.required`: `AuthProxy` after `SSOProvider` with the asserted text; `Collie` last with the asserted text; the soft-dependency comment now names `marketplace-collie` among the gates that would wedge installs without them and says the inbox waits for Collie's token (README.md). `templates.release` `dependsOn` += `- name: oauth2-proxy`. `description` names `factory8-sessions.<base-domain>` (SSO) and `factory8-inbox.<base-domain>` (Collie's token). `base/deployment.yaml`: the comment over the two refs becomes "The ship flow's settings are settings items (metadata.yaml). Still optional: a cleared answer is an absent key, and the basic issue→PR flow needs neither." — the refs themselves stay `optional: true`, `replicas: 1` stays. Overlay: worker `newTag: "0.2.0"`; the `TODO(registry)` comment becomes: factory8's own images (worker, inbox, the sandbox image in `FACTORY8_IMAGES`) are tagged with `spec.version` in metadata.yaml — move them together; until Factory8's CI publishes the Nix-built images (issue #349 gap 1) these tags are placeholders.
- [ ] **Step 4: Run the test** — Expected: all `ok`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/metadata.yaml apps/factory8/base/deployment.yaml apps/factory8/overlays/librepod/kustomization.yaml
git commit -m "feat(factory8): ship-flow settings, viewer token setting, Collie and oauth2-proxy dependencies, 0.2.0"
```

### Task 7: Point the launch tile at the Temporal UI (spec §11.5)

**Files:**
- Modify: `apps/factory8/overlays/librepod/ingressroute.yaml:5-7` (`metadata.annotations`)

**Interfaces:**
- Consumes: nothing.
- Produces: the app's launch link `https://temporal.<base-domain>/` instead of `https://factory8.<base-domain>`, a host no route serves.

- [ ] **Step 1: Write the failing test** — render check, then:

```bash
ck "launch tile points at the Temporal UI" 'select(.kind=="IngressRoute" and .metadata.name=="temporal-web") | .metadata.annotations["librepod.org/launch"]' '/'
```

- [ ] **Step 2: Run it** — Expected: FAIL (`got []`).
- [ ] **Step 3: Implement.** `annotations: {librepod.org/launch: "/"}` on IngressRoute `temporal-web`, with a one-line comment: the app's only route in its own namespace is the front door the marketplace launches; without the annotation the tile falls back to `factory8.<base-domain>`, which nothing serves.
- [ ] **Step 4: Run the test** — Expected: `ok`.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/overlays/librepod/ingressroute.yaml
git commit -m "fix(factory8): point the launch tile at the Temporal UI"
```

### Task 8: `apps/factory8/README.md`

**Files:**
- Create: `apps/factory8/README.md`

**Interfaces:**
- Consumes: the settings item names (Task 6), the hosts (Task 5), the Collie procedure (spec §7.10).
- Produces: documentation only.

- [ ] **Step 1: Write the failing test**

```bash
set -euo pipefail
R=apps/factory8/README.md
for n in $(yq '.spec.settings.items[].name' apps/factory8/metadata.yaml); do grep -q "$n" "$R" || { echo "README does not mention $n"; exit 1; }; done
grep -q 'temporal.<base-domain>' "$R" && grep -q 'factory8-sessions.<base-domain>' "$R" && grep -q 'factory8-inbox.<base-domain>' "$R"
grep -qF 'kubectl -n collie exec deploy/collie -- collie durable attach factory8 --url https://factory8-inbox.<base-domain> --token-env FACTORY8_INBOX_TOKEN' "$R"
grep -qF 'kubectl -n collie rollout restart deploy/collie' "$R" && grep -q 'openssl rand -hex 32' "$R" && grep -q '#349' "$R"
! grep -nE 'libre\.pod|librepod\.dev' "$R"
```

- [ ] **Step 2: Run it** — Expected: FAIL (`No such file or directory`).
- [ ] **Step 3: Write the README** with these sections: **What gets deployed** — control plane in `factory8` (Postgres, Temporal + Web UI, the shared worker), data plane in `factory8-sandboxes` (namespace, RBAC, sandbox Secret, StorageClass `factory8-workspace`, PVC `factory8-sessions`, the session viewer, the Collie inbox) — and a host table: `temporal.<base-domain>` (Temporal UI, SSO), `factory8-sessions.<base-domain>` (session viewer, SSO — Traefik adds the viewer token after sign-in), `factory8-inbox.<base-domain>` (Collie inbox, Collie's token only, TLS only). **Install settings** — one row per settings item (names from the test) plus how to add a repository: add a `"https://github.com/<owner>/<repo>": "<sandbox image>"` entry to `FACTORY8_IMAGES`. **Storage** — `factory8-workspace` frees a step's workspace folder with its PVC (`onDelete: delete`); `factory8-sessions` keeps every run's logs (`<runId>-<stage>/` folders, retained). **Collie inbox** — the procedure, verbatim: make a token (`openssl rand -hex 32`, 32 random bytes or more), add it to Collie's custom variables as `FACTORY8_INBOX_TOKEN` and wait for Collie to restart (the settings save restarts it); then the two `kubectl` commands above; keep the variable — it is the copy the inbox reads. Until then the inbox pod waits and the app's Kustomization reports not Ready while everything else runs. **Image tags** — `ghcr.io/factory8/{worker,inbox,sandbox}` are tagged with `spec.version` and not published yet (#349 gap 1): a fresh install shows `ImagePullBackOff` on the worker until they are; sandbox pods need images imported on the node (upstream pins `imagePullPolicy: Never`). `<base-domain>` throughout; no real hosts.
- [ ] **Step 4: Run the test** — Expected: exit 0, no output.
- [ ] **Step 5: Commit**

```bash
git add apps/factory8/README.md
git commit -m "docs(factory8): README — hosts, settings, Collie inbox procedure, image tags"
```

### Task 9: The full local gate, then the live checks

**Files:** none (fix and re-commit wherever a gate fails).

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Re-run the assertion blocks against a fresh render check** (`Valid: 32, Skipped: 1` of 33): Tasks 1, 3, 4, 5, 6 and 7 in full, and Task 2's block minus the five lines Task 3 re-asserts with the renderer present (`viewer containers in order`, `no literal env values in the viewer containers`, `viewer mounts`, `farm mounts`, `viewer volumes`). Expected: every line `ok`, no `FAIL`.
- [ ] **Step 2: Flux renders and substitutes the release** — the working dry-run form, then the workflow's own form:

```bash
yq '.spec.templates.release' apps/factory8/metadata.yaml > /tmp/f8-ks.yaml
flux build kustomization marketplace-factory8 --path apps/factory8/overlays/librepod --kustomization-file /tmp/f8-ks.yaml --dry-run > /tmp/f8-flux.yaml
grep -o '\${[^}]*}' /tmp/f8-flux.yaml | sort -u
flux build kustomization factory8 --path apps/factory8/overlays/librepod --local-sources GitRepository/flux-system/librepod-apps=./ --dry-run || true
bash scripts/check-app-components.sh factory8
bash scripts/detect-changed-apps.sh master | grep -x factory8
```

Expected: the first `flux build` exits 0; the `grep` prints exactly `${BASE_DOMAIN}` (every `:=libre.pod` default consumed, nothing else left for the marketplace to fill); the workflow's form prints `dry-run mode requires a kustomization file` and is tolerated, as in CI; `check-app-components.sh` prints `OK`; `detect-changed-apps.sh` prints `factory8` (so the PR's validate-apps matrix includes the app).
- [ ] **Step 3: Live checks (the issue's "Done when")** — only if `kubectl --kubeconfig "$HOME/.kube/librepod-dev.config" get nodes` works and the images are available; otherwise skip to Step 4 and carry these commands verbatim in the PR body as the hand-off. Install with the `verify-app` skill (`.claude/skills/verify-app`, PR artifact mode) or `kubectl apply` of the dry-run render. On a dev install whose OpenBao entry predates the new item, add the token without clobbering the other keys: `bao kv patch apps/factory8 FACTORY8_VIEWER_TOKEN=$(openssl rand -hex 32)` (in `openbao-0`, with `BAO_TOKEN` from `Secret openbao-credentials` key `root-token`). `<base-domain>` below is the dev cluster's domain.

```bash
kubectl -n factory8-sandboxes get role factory8-worker -o jsonpath='{.rules[?(@.resources[0]=="persistentvolumeclaims")].verbs}'; echo   # [create get delete]
kubectl get sc factory8-workspace -o jsonpath='{.provisioner} {.reclaimPolicy} {.parameters.onDelete}'; echo                    # k8s-sigs.io/nfs-subdir-external-provisioner Delete delete
kubectl -n factory8-sandboxes get pvc factory8-sessions                                                                                   # Bound
kubectl -n factory8-sandboxes get middleware factory8-viewer-token -o jsonpath='{.spec.headers.customRequestHeaders.Authorization}'; echo
kubectl -n factory8-sandboxes delete middleware factory8-viewer-token && sleep 35 && kubectl -n factory8-sandboxes get middleware factory8-viewer-token
kubectl -n factory8-sandboxes logs deploy/factory8-viewer -c middleware --tail=5                                           # no "apply failed", no "Permission denied"
curl -sk -o /dev/null -w '%{http_code}\n' https://factory8-inbox.<base-domain>/                                             # 401
curl -sk -o /dev/null -w '%{http_code}\n' https://factory8-sessions.<base-domain>/                                          # the IdP redirect (302), never the viewer
( kubectl -n factory8-sandboxes port-forward svc/factory8-viewer 18080:80 >/dev/null 2>&1 & sleep 2; curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18080/; kill %1 )   # 401 without the token
```

Expected: the outputs in the comments. Step lifecycle (needs a worker image; until #349 gap 1 a node-imported one — `flux suspend kustomization marketplace-factory8` first, `kubectl -n factory8 set image deploy/factory8-worker worker=<imported tag>` plus the container's `imagePullPolicy: Never`, resume afterwards): run `f8 run` on a test issue; while a step runs `kubectl -n factory8-sandboxes get pvc` shows `factory8-<runId>-<stage>` on `factory8-workspace`, gone after the step, with `<runId>-<stage>/` under the sessions folder in the viewer. With Collie attached (README procedure): a run waiting on a question shows a card in Collie and answering it resumes the run. `kubectl delete ns factory8-sandboxes` (uninstall) removes the rendered Middleware with it.
- [ ] **Step 4: Open the PR against `master`** — title `apps/factory8: catch up with factory8's deploy/ (M7/M8)`, body: a summary per spec §1, the decision log from spec §12, and either the live-check results or the Step 3 commands as the hand-off. Never merge.

## Self-review notes

- **Spec coverage:** §7.1 → Task 1; §7.2–7.3 → Task 2; §7.4 → Task 3; §7.5 → Task 4; §7.6 → Tasks 2 and 4 (the base wiring lands with each component); §7.7 → Tasks 1, 2, 3, 4, 5, 6 (each overlay change with the resource that needs it); §7.8 → Task 6; §7.9 → Task 2; §7.10 → Task 8; §9 local → every task + Task 9; §9 live → Task 9 Step 3; §11.5 → Task 7. §8 (existing installs) needs no change — nothing to migrate.
- **Type consistency:** resource, ConfigMap, Secret, Middleware and settings names are identical across tasks (`factory8-viewer`, `factory8-viewer-token`, `factory8-viewer-middleware`, `factory8-viewer-settings`, `factory8-inbox`, `factory8-inbox-settings`, `factory8-workspace`, `factory8-sessions`, `viewer`, `inbox`, `FACTORY8_VIEWER_TOKEN`).
- **Proportion:** every assertion block and both loop scripts were run against a throwaway prototype of the whole change (33 documents render; kubeconform clean; 54 render assertions and 17 metadata assertions pass; the flux dry-run exits 0 with only `${BASE_DOMAIN}` left).
