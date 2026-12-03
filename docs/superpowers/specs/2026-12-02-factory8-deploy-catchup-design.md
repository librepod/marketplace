# apps/factory8: catch up with factory8's `deploy/` (M7/M8) — Design

**Status:** design written in an unattended run — every open call was made from issue #435, upstream
`factory8/factory8@6d972d4` (`master`) and this repo, and is listed in §12 for the owner to overrule.
Builder check: "nothing important left"; its three minor notes are folded in (§6.3, §7.7, §9).
**Date:** 2026-12-02
**Issue:** #435
**Scope:** `apps/factory8/**`, `renovate.json5` (one entry)

## 1. Intent

`apps/factory8` was written from factory8's `deploy/` on 2026-11-16 (#351). Since then upstream landed M7
(a task queue per project, the plugin pinned at the image's commit) and M8 (session logs on their own
volume, a session viewer, a Collie inbox). The app has not followed, and two of the gaps break every run
on a catalog install: the worker asks for a `StorageClass factory8-workspace` that doesn't exist (each
step's PVC stays Pending and its pod never starts), and it deletes each step's PVC without the RBAC to do
so. On top of that the `ship` flow needs two settings the app never asks for, there is no session viewer
and no way to answer a question from the phone, and the `FACTORY8_REVIEW_MODEL` text still carries a rule
upstream dropped.

Why: an install from the catalog brings up a Ready control plane that nothing can use. This change ports
the missing resources and wiring from `deploy/` — resources and wiring, not the `libre.pod` values — so a
catalog install matches what this repo's own factory8 runs already use.

## 2. Goals

- A step's workspace PVC can be created and deleted: StorageClass `factory8-workspace` exists, and the
  worker's Role has `delete` on PVCs.
- Session logs live on their own volume: PVC `factory8-sessions` (nfs-client, RWX, 20Gi) in
  `factory8-sandboxes`; a step's logs land under `<runId>-<stage>/` on it.
- The session viewer (agentsview) at `https://factory8-sessions.<base-domain>` behind the cluster's SSO,
  its bearer-token gate intact and the token generated as an install setting — no hand-applied Secret or
  Middleware.
- The Collie inbox at `https://factory8-inbox.<base-domain>`, gated by Collie's own
  `FACTORY8_INBOX_TOKEN`; Collie declared as a dependency.
- `FACTORY8_PLUGIN` and `FACTORY8_BANDS` are install settings with upstream's defaults, so
  `f8 run --flow ship` works on a fresh install without hand-added custom variables.
- Shared worker at `replicas: 1`, image tags wired under one convention; the `FACTORY8_REVIEW_MODEL`
  description fixed; `spec.version` bumped; `dependsOn` and `dependencies` list oauth2-proxy and Collie.
- `validate-apps` green for `apps/factory8`; the issue's "Done when" checks pass on a live cluster.

## 3. Non-goals

- Publishing `factory8-worker`, `factory8-inbox` or the sandbox image (#349 gap 1). This design assumes
  the tags exist and wires them; §10 says what a fresh install looks like until they do.
- The worker's hardcoded `imagePullPolicy: Never` for sandbox pods and its hardcoded class and claim
  names — upstream code.
- Making the worker default `FACTORY8_PLUGIN` / `FACTORY8_BANDS` itself (upstream). When it does, the
  two settings items can go.
- A project worker per repo (M7's `deploy/projects/factory8.yaml`): this repo's own worker lives in
  `.factory8/worker.yaml` (#385) and is not part of the app.
- `deploy/rename-cutover.md` (pre-rename installs), and what the issue lists as kept on purpose: the
  settings mechanism for secrets, `${BASE_DOMAIN}` substitution, the `SSOClient`, `components/postgres`,
  Temporal reading `factory8-settings/DB_PASSWORD`.
- Optional install-time components (#258): no mechanism exists today (§6.1).

## 4. Anti-goals

- A fresh install less Ready than today's because of something a user may not have (Collie, a published
  worker image). The one accepted exception is the inbox waiting for Collie's token (§6.3, §10);
  everything else must converge without Collie and without the worker image.
- Losing the viewer's token gate "to make it simpler": behind SSO alone, the Service is readable from any
  pod — sandboxes included.
- Any settings value reaching a manifest through Flux `${VAR}` substitution or the legacy
  `substituteFrom` path.
- Drift from upstream's resource semantics: names, sizes, reclaim behaviour, the six bands, the
  `websecure`-only inbox route.

## 5. Established facts (verified 2026-12-02)

Do not re-derive.

**Upstream, `factory8/factory8@6d972d4`:**

- `worker/src/activities.ts`: `workspacePvc` hardcodes `storageClassName: 'factory8-workspace'`, RWO,
  10Gi; `sandboxPod` mounts PVC `factory8-sessions` with `subPath: <runId>-<stage>` at `/f8-logs` and
  `envFrom` Secret `factory8-sandbox`; `deleteWorkspace` deletes the step PVC; the sandbox container's
  `imagePullPolicy` is `Never`; the namespace is hardcoded `factory8-sandboxes`.
- `shipConfig()` in the same file needs `FACTORY8_BANDS` — JSON with `design`, `acceptance`,
  `implement` (a non-empty list), `review`, `diagnose`, `finish`, each with a non-empty `model`; there is
  no fallback to `FACTORY8_MODEL` — and both `FACTORY8_PLUGIN` and `FACTORY8_PLUGIN_REF`.
  `FACTORY8_PLUGIN_REF` is baked into every image by `lib.workerImage` (`flake.nix`, `config.Env`), so a
  Deployment never sets it. The basic issue→PR flow reads none of these.
- `worker/src/main.ts`: throws at start without `FACTORY8_MODEL`, `FACTORY8_REVIEW_MODEL` or a non-empty
  `FACTORY8_IMAGES`; one task queue per repo in `FACTORY8_IMAGES`.
- `deploy/sessions.yaml`: StorageClass `factory8-workspace` (`provisioner:
  k8s-sigs.io/nfs-subdir-external-provisioner`, `reclaimPolicy: Delete`, `parameters.onDelete: delete`,
  no `pathPattern` — the provisioner's v4.0.2 deletes only a folder at the export's root); PVC
  `factory8-sessions` (nfs-client, RWX, 20Gi) in `factory8-sandboxes`. `deploy/worker.yaml`: PVC verbs
  `[create, get, delete]`.
- `deploy/viewer.yaml`: Deployment `factory8-viewer` with init `farm-dir`, container `viewer`
  (`ghcr.io/kenn-io/agentsview:0.47.0@sha256:5890415a43dfb9314a95ee3eb9f425af61ec4772b458f031b4e4dfa4def61ccc`,
  `CLAUDE_PROJECTS_DIR=/farm/.claude/projects`, telemetry and update check off, `AGENTSVIEW_AUTH_TOKEN`
  from Secret `factory8-viewer` key `token`) and sidecar `farm`
  (`busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec`),
  a 30 s loop that links each `/sessions/*/projects/*/<step>` into `/farm/.claude/projects/<step>`, prunes
  dead links and calls `POST /api/v1/sync` with the bearer token; `automountServiceAccountToken: false`;
  volumes `farm` and `data` emptyDir, `sessions` = PVC `factory8-sessions` read-only; Service :8080;
  IngressRoute with `oauth2-errors`, `oauth2-forwardauth`, then Middleware `factory8-viewer-token`
  (`Authorization: Bearer <token>`). The Secret and the Middleware come from an untracked
  `deploy/viewer-token.yaml`. agentsview is a Go binary on `debian:bookworm-slim`: no node, no curl.
  Latest upstream release is v0.49.1; upstream pins 0.47.0.
- `deploy/inbox.yaml`: Deployment `factory8-inbox` (`TEMPORAL_ADDRESS=temporal-frontend.factory8:7233`,
  `FACTORY8_VIEWER_URL`, `FACTORY8_INBOX_TOKEN` from Secret `factory8-inbox` key `token`, `factory8-sessions`
  read-only at `/sessions`, `automountServiceAccountToken: false`); Service :8080; IngressRoute on
  `websecure` only ("the token never crosses plain HTTP, not even to a redirect"); ExternalSecret reading
  `apps/collie` property `FACTORY8_INBOX_TOKEN`. `inbox/src/main.ts` throws without the token and the
  viewer URL; the ask's link reads `<sessions>/<runId>-<stage>/state/session`.
- `deploy/worker.yaml` env: `FACTORY8_PLUGIN=https://github.com/factory8/factory8`; `FACTORY8_BANDS` with
  six bands — `glm-5.3` everywhere but `finish` (`glm-5.3-flash`), effort `high` (`implement`: `medium`,
  `high`).
- Upstream has no `.github/workflows`, and an anonymous pull token for `ghcr.io/factory8/{worker,inbox,sandbox}`
  is denied: nothing is published.
- Collie (`AltanS/collie`, `docs/durable-agents.md`): `collie durable attach <name> --url https://… --token-env <VAR>`
  reads the token from the environment at attach time and copies it into `sources.json`; the bridge
  needs a restart afterwards; tokens should be 32 random bytes or more.

**This repo:**

- `apps/factory8/base/kustomization.yaml`: a two-namespace app with no root `namespace:`; every resource
  carries an explicit namespace; generated ConfigMaps get theirs from name-regex patches (`factory8.*`,
  `postgres.*`) that run before the hash suffix is added. `labels: includeSelectors/includeTemplates` adds
  `app.kubernetes.io/name: factory8` to everything.
- `apps/factory8/components/factory8-sandboxes/`: the Namespace, the worker's Role/RoleBinding (PVC verbs
  `[create, get]`) and the sandbox settings ExternalSecret. `components/postgres` generates its ConfigMap
  from `postgres.env` — the precedent for env files inside components.
- `apps/factory8/overlays/librepod/`: `images:` worker `0.1.0` with a `TODO(registry)` comment saying to
  keep the tag equal to `spec.version`, `postgres` `17-alpine`; `patch-storage-class.yaml` targets PVC
  `postgres`; the `temporal-web` IngressRoute lives in the overlay.
- `apps/factory8/metadata.yaml`: `allowCustom: true`; `FACTORY8_MODEL` default `glm-5.3`,
  `FACTORY8_REVIEW_MODEL` default `glm-5.3-flash` ("must differ"); `FACTORY8_IMAGES` default
  `{"https://github.com/factory8/factory8": "ghcr.io/factory8/sandbox:0.1.0"}`; `dependsOn: traefik,
  storage, casdoor-sso-controller`; the kata and litellm dependencies are deliberately not gates.
- `apps/nfs-provisioner`: `nfs-client` uses the same provisioner, image pinned `v4.0.2`, with
  `pathPattern ${.PVC.namespace}/${.PVC.name}`, `onDelete: retain`, `reclaimPolicy: Retain`.
- Marketplace (`ui/packages/server/src/installed/install-settings.ts`, `installed.service.ts`): a
  cleared question is stored as an absent key; a generated item reuses the stored value, then its default,
  then a fresh value; the resolved map replaces the entry whole; `storedToRequest` claims stored keys that
  became items (no duplicate custom variable after a reinstall). A settings edit changes nothing in Gogs,
  and user apps have no update flow: a new `spec.version` reaches an install only through reinstall, which
  re-resolves settings. `dependencies.required` is catalog text only; `dependsOn` is the only gate. The
  launch tile reads IngressRoutes in the app's own namespace (`factory8`), so routes in
  `factory8-sandboxes` leave the Temporal UI as the front door.
- Platform: ESO `2.11.0` creates Secrets only (`creationPolicy` Owner/Merge/Orphan/None; no templating of
  other kinds). Flux has no per-resource health-check opt-out (its annotations cover ssa, force, prune,
  reconcile, substitute and decrypt), so with `wait: true` any non-available Deployment keeps the
  Kustomization `Ready=False`. Traefik `v3.7.13`: a `headers` middleware takes literal values.
  `external-secrets-reloader` is a system app and rolls Deployments whose Secret changes.
- Conventions that apply (`.claude/skills/librepod-app`): base/overlay split with no tag in base,
  `${BASE_DOMAIN:=libre.pod}`, settings via OpenBao + ESO and never `substituteFrom`, non-secret env in a
  `.env` + `configMapGenerator`, bundled third-party workloads as kustomize Components with both label
  pairs hardcoded and no transformers inside, braceless `$VAR` in inline shell. Precedents for in-cluster
  API calls with a pod's ServiceAccount token: `apps/step-certificates/components/bootstrap-step-resources/job.sh`
  (plain curl), `apps/openbao/components/*/job.yaml` (`alpine/k8s`), `apps/headscale/components/bootstrap-api-key/job.sh`
  (kubectl download ladder). `curlimages/curl` runs `sh -c` in `apps/firefly-iii`, pinned through the
  overlay `images:`.
- `renovate.json5`: the kustomize manager scans `apps/*/overlays/*/kustomization.yaml`; vendored
  dependency images are disabled by name; everything under `apps/<app>/` forms one Renovate group.

## 6. Approaches

### 6.1 Where the viewer and inbox live

- **(A) Mandatory kustomize Components composed from `base/kustomization.yaml` — chosen.**
  `components/factory8-viewer/` and `components/factory8-inbox/`, each with its Deployment and Service;
  the IngressRoutes in the overlay. The issue asks for components, the librepod-app skill puts bundled
  third-party workloads (agentsview) there, and both mount `factory8-sessions`, which the data-plane
  component owns.
- (B) Optional install-time components — the better fit for installs without Collie, but #258 is still
  open: `metadata.yaml` has no toggles for app-local pieces and the installer renders one fixed path. Not
  buildable today; it is the follow-up that lets the inbox become opt-in (§11).
- (C) Fold both into `components/factory8-sandboxes/` — rejected: that component is the data plane's
  prerequisites (namespace, RBAC, Secret); two more workloads with their own selectors don't belong in
  it, and the issue names separate components.

The issue reserves this choice for the owner. It is decided here because the repo leaves one buildable
option (§12, row 1).

### 6.2 The viewer's token Middleware

Traefik has to add `Authorization: Bearer <token>` after SSO so a signed-in user never sees a token
form, while a direct call at the Service — from a sandbox, say — still needs the token. That puts a
secret inside a non-Secret resource, and nothing installed can template one (§5).

- **(A) A renderer sidecar in the viewer pod applies the Middleware from the Secret — chosen.** A third
  container (`middleware`, `curlimages/curl`) loops every 30 s and server-side-applies the Middleware
  `factory8-viewer-token` (`PATCH` with `application/apply-patch+yaml`, which creates or updates) using a
  projected ServiceAccount token scoped to `patch`/`create` on `middlewares` in `factory8-sandboxes`.
  Converges within 30 s of a token change or a hand deletion, adds no bootstrap machinery, and the other
  two containers keep `automountServiceAccountToken: false`.
- (B) A bootstrap Job, the headscale convention (alpine + the kubectl download ladder) — rejected: a
  one-shot Job can't track a value; it re-runs only once Flux recreates it after its TTL, and it
  downloads ~60 MB of kubectl to write one header.
- (C) Flux `postBuild.substituteFrom` — rejected: the legacy secrets path the skill forbids for new
  apps; it needs a copy of the token in `flux-system`, and the first reconcile has no Secret to read.
- (D) Drop the token gate: SSO plus a NetworkPolicy admitting only the traefik namespace — rejected: it
  changes upstream's security model, leans on CNI enforcement, and contradicts the issue's "generate the
  viewer token … create its Middleware".
- (E) A reverse-proxy sidecar that adds the header for requests carrying SSO identity headers — rejected:
  any in-cluster caller can forge those headers, so it needs (D)'s NetworkPolicy anyway, plus an image.

Image for (A): `curlimages/curl` over `alpine/k8s` — a raw apply call has no kubectl version-skew
window, the image is small, the repo already uses it, and Renovate tracks it through the overlay.

### 6.3 Who owns the inbox token

- **(A) Collie's entry, read across apps — chosen.** An ExternalSecret in `factory8-sandboxes` reads
  `apps/collie` property `FACTORY8_INBOX_TOKEN` into Secret `factory8-inbox` (key `token`), as upstream.
  The user adds that custom variable to Collie and runs `collie durable attach … --token-env FACTORY8_INBOX_TOKEN`;
  one value, in Collie's settings, as the issue asks.
- (B) A factory8-generated token the user copies into Collie — rejected: generated items are never shown
  (the dialog hides them), so the user would have to fish the token out of OpenBao or `kubectl`; it
  contradicts the issue; and Collie copies the token into `sources.json` at attach anyway.
- The accepted consequence of (A): until Collie's entry holds the token, the inbox Secret doesn't exist,
  the inbox pod waits in `CreateContainerConfigError` and the Kustomization is `Ready=False` (no
  per-resource opt-out). The rest of the app works; the dependency text and the README say exactly what
  to do. §10, row 1.
- (C) Keep the app Ready without Collie by switching `templates.release` to `wait: false` plus an
  explicit `healthChecks` list that omits the inbox — rejected: the list must name every workload by hand
  (Temporal's chart, Postgres, the worker, the viewer, both PVCs), so a later resource is silently
  unchecked, and it abandons the repo-standard template for a problem that #258 solves properly.

### 6.4 The ship flow's settings

- **(A) Settings items with upstream's defaults — chosen.** `FACTORY8_PLUGIN` (string) and
  `FACTORY8_BANDS` (text), neither required; the worker's refs stay `optional: true` because a cleared
  answer is an absent key.
- (B) Leave them as custom variables and document it — rejected: the issue's point is that `ship` "cannot
  run unless the installer knows to add them by hand".
- (C) Default them in the worker — an upstream change, out of scope.

### 6.5 Image tags

- **(A) `spec.version` for every `ghcr.io/factory8/*` image — chosen.** The overlay's existing comment
  already binds the worker tag to `spec.version`; extending that to the inbox and the sandbox default
  gives one rule and one place to bump. Until #349 gap 1 publishes them, the tags are the placeholders
  they are today.
- (B) Nix-hash tags as in `deploy/` — only node-imported images carry them; nothing is pushed under
  them.
- (C) Build and push the images from this repo, as the sandbox image workflow does — that is #349 gap
  1, out of scope.

## 7. The change

### 7.1 `components/factory8-sandboxes/`

- `sessions.yaml` (new): the StorageClass and the PVC as upstream has them — `reclaimPolicy: Delete`,
  `onDelete: delete`, no `pathPattern` (keep upstream's comment about why); PVC `factory8-sessions`,
  `ReadWriteMany`, 20Gi, `namespace: factory8-sandboxes`. Per the skill the PVC carries no
  `storageClassName` here; the overlay patches `nfs-client` in (7.7).
- `rbac.yaml`: PVC verbs `[create, get, delete]`; header comment updated.
- `kustomization.yaml`: `sessions.yaml` added.

### 7.2 `components/factory8-viewer/` (new)

- `deployment.yaml`: `factory8-viewer`, 1 replica, `namespace: factory8-sandboxes`,
  `automountServiceAccountToken: false`, `serviceAccountName: factory8-viewer-middleware` (its token is
  mounted into the renderer only, 7.4). Containers as upstream — init `farm-dir`, `viewer` (agentsview,
  port 8080 named `http`, the three non-secret variables via `envFrom` the component's ConfigMap,
  `AGENTSVIEW_AUTH_TOKEN` from Secret `factory8-viewer` key `token`, `sessions` read-only at `/sessions`,
  `farm` read-only, `data` read-write), `farm` (the 30 s loop, `TOKEN` from the same Secret) — plus the
  `middleware` sidecar. Volumes: `farm` and `data` emptyDir, `sessions` = PVC `factory8-sessions`,
  `readOnly: true`. The farm loop is ported braceless: upstream's `step=${d#/sessions/}` becomes
  `step=$(echo "$d" | cut -d/ -f3)`, because Flux's substitution would rewrite any `${…}` in the
  manifest (if a braced form ever can't be avoided, the Deployment takes the
  `kustomize.toolkit.fluxcd.io/substitute: disabled` annotation; it holds no `${BASE_DOMAIN}`).
- `viewer.env` + a `configMapGenerator` in the component for `CLAUDE_PROJECTS_DIR`,
  `AGENTSVIEW_TELEMETRY_ENABLED`, `AGENTSVIEW_DISABLE_UPDATE_CHECK`.
- `service.yaml`: `factory8-viewer`, port 80 → `targetPort: http`.
- Labels per the skill: `app.kubernetes.io/name: factory8` and `app.kubernetes.io/component: viewer` on
  the Deployment selector, the pod template and the Service selector; no transformers in the component.

### 7.3 The viewer token's ExternalSecret

In the viewer component: ExternalSecret `factory8-viewer-settings` → Secret `factory8-viewer`,
`data:`-selected (`FACTORY8_VIEWER_TOKEN` → `token`) from `apps/factory8` — the sandbox Secret's pattern,
so nothing else in the entry reaches the pod.

### 7.4 The token renderer

- `rbac.yaml` in the viewer component: ServiceAccount `factory8-viewer-middleware`; Role in
  `factory8-sandboxes` with `apiGroups: [traefik.io]`, `resources: [middlewares]`, `verbs: [patch, create]`
  and nothing else; RoleBinding.
- The sidecar: image `curlimages/curl` (tag in the overlay), `TOKEN` from Secret `factory8-viewer` key
  `token` (non-optional — the pod waits until ESO has synced it), a projected volume (`serviceAccountToken`
  with `expirationSeconds: 3600`, the `kube-root-ca.crt` ConfigMap, the namespace through the downward
  API) mounted at `/var/run/secrets/kubernetes.io/serviceaccount` in this container only, and an inline
  `sh -c` loop with braceless variables only:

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

  A successful call prints nothing — the apply response is the stored Middleware, token included, so
  `-o /dev/null` discards it. A failed call logs and retries on the next tick; the container never exits.
  Flux never sees the object (it isn't in the Kustomization), so nothing prunes it but the namespace's
  deletion, and its own field manager means no conflict with Flux's applies.

### 7.5 `components/factory8-inbox/` (new)

- `deployment.yaml`: `factory8-inbox`, `namespace: factory8-sandboxes`, `automountServiceAccountToken:
  false`, image `ghcr.io/factory8/inbox` (no tag), `envFrom` the component's ConfigMap built from
  `inbox.env` — `TEMPORAL_ADDRESS=temporal-frontend.factory8:7233` (cross-namespace: the inbox is not in
  `factory8`) and `FACTORY8_VIEWER_URL=https://factory8-sessions.${BASE_DOMAIN:=libre.pod}` (substituted
  in ConfigMap data) — `FACTORY8_INBOX_TOKEN` from Secret `factory8-inbox` key `token` (non-optional:
  fail closed), `factory8-sessions` read-only at `/sessions`, port 8080 named `http`. Labels with
  `app.kubernetes.io/component: inbox`.
- `service.yaml`: port 80 → `http`.
- `externalsecret-inbox.yaml`: as upstream — `apps/collie` property `FACTORY8_INBOX_TOKEN` → Secret
  `factory8-inbox` key `token`, `creationPolicy: Owner`, `deletionPolicy: Retain`.

### 7.6 `base/kustomization.yaml`

- `components:` += `../components/factory8-viewer`, `../components/factory8-inbox`.
- ConfigMap namespace patches += `viewer.*` and `inbox.*` → `factory8-sandboxes` (pre-hash names, same
  comment).

### 7.7 `overlays/librepod/`

- `kustomization.yaml` `images:` — worker `newTag: "0.2.0"`, `ghcr.io/factory8/inbox` `0.2.0`,
  `ghcr.io/kenn-io/agentsview` `newTag: "0.47.0"` with
  `digest: sha256:5890415a43dfb9314a95ee3eb9f425af61ec4772b458f031b4e4dfa4def61ccc`, `curlimages/curl` at
  the current 8.x tag. The `TODO(registry)` comment is rewritten: factory8's images are tagged with
  `spec.version`; until Factory8's CI publishes them (#349 gap 1) these tags are placeholders.
- `patch-storage-class.yaml` becomes two documents — `postgres` and `factory8-sessions`, each →
  `nfs-client` — and the `patches:` entry for it loses its `target:`: kustomize refuses a `target` on a
  multi-document patch (as `apps/firefly-iii` notes), and each document matches its PVC by name and
  explicit `namespace` (this app has two namespaces, so each document carries the one it patches).
- Two IngressRoutes (`namespace: factory8-sandboxes`, `priority: 1`, their own file(s)): the viewer on
  `Host(\`factory8-sessions.${BASE_DOMAIN:=libre.pod}\`)`, `web` and `websecure`, middlewares
  `oauth2-errors`, `oauth2-forwardauth` (namespace `oauth2-proxy`), then `factory8-viewer-token`, Service
  `factory8-viewer:80`; the inbox on `Host(\`factory8-inbox.${BASE_DOMAIN:=libre.pod}\`)`, `websecure`
  only, no middleware, Service `factory8-inbox:80`. Neither gets a `librepod.org/launch` annotation: a
  `false` would remove the app's whole launch tile, and the launch lookup never reads this namespace.

### 7.8 Worker and `metadata.yaml`

- `metadata.yaml` settings: `FACTORY8_REVIEW_MODEL` description → "LiteLLM model name the reviewer agents
  use."; `FACTORY8_IMAGES` default → `…ghcr.io/factory8/sandbox:0.2.0`; new items
  - `FACTORY8_PLUGIN` — string, default `https://github.com/factory8/factory8`, not required:
    "Repository of the plugin whose skills the ship flow's steps load. The commit is pinned in the worker
    image."
  - `FACTORY8_BANDS` — text, not required, default = upstream's six-band JSON verbatim (`glm-5.3`,
    `finish` on `glm-5.3-flash`, efforts `high`, implement `medium` then `high`): "Model and effort per
    ship-flow band. Each band needs a model; keep them in step with the model settings above. The implement
    ladder is a list — the first entry is the first attempt."
  - `FACTORY8_VIEWER_TOKEN` — `sensitive: true`, `generate: length: 64` (32 random bytes).
  The comment above `settings:` is updated: the ship flow's settings are items now; custom variables
  reach the worker only when it references them.
- `base/deployment.yaml`: the two refs stay `optional: true` (a cleared answer is an absent key; the
  basic flow needs neither); comment updated. `replicas: 1` stays.
- `dependencies.required` += `AuthProxy` — "oauth2-proxy (provided by oauth2-proxy app) — signs users into
  the session viewer at factory8-sessions.<base-domain>" — and `Collie` — "Collie (provided by collie
  app) — the inbox at factory8-inbox.<base-domain> answers only to Collie's FACTORY8_INBOX_TOKEN custom
  variable; add it to Collie's settings and the inbox starts".
- `templates.release` `dependsOn` += `oauth2-proxy`. Collie is not a gate: extend the existing
  soft-dependency comment (a `dependsOn` on `marketplace-collie` would wedge installs without Collie).
- `description` gains the viewer and inbox hosts; `version: "0.2.0"`.

### 7.9 `renovate.json5`

`ghcr.io/kenn-io/agentsview` joins the disabled vendored-dependency list, with a comment: the farm
sidecar's `/api/v1/sync` call and the `AGENTSVIEW_*` names are a contract with this version; bump it by
hand and re-check them.

### 7.10 `apps/factory8/README.md` (new)

What the app deploys (control plane, data plane, viewer, inbox) and the hosts; the settings table
including the new items and how to add a repo to `FACTORY8_IMAGES`; the Collie procedure — add
`FACTORY8_INBOX_TOKEN` to Collie's custom variables (32 random bytes or more, e.g. `openssl rand -hex 32`)
and wait for Collie to restart, then
`kubectl -n collie exec deploy/collie -- collie durable attach factory8 --url https://factory8-inbox.<base-domain> --token-env FACTORY8_INBOX_TOKEN`
and `kubectl -n collie rollout restart deploy/collie`; keep the variable — it is the copy the inbox reads;
and the image-tag note (§10, row 2). No personal hosts: `<base-domain>` throughout.

## 8. Existing installs

An installed 0.1.0 stays on 0.1.0 until a reinstall (no update flow; a settings edit changes nothing in
Gogs). Reinstall keeps the OpenBao entry: `DB_PASSWORD` and the other answers survive, the two former
custom variables are claimed by their items, `FACTORY8_VIEWER_TOKEN` is generated fresh. Nothing to
migrate — the StorageClass, the PVC, the Role verb and the two components are additions.

## 9. Verification

Local — what `validate-apps` runs, plus assertions on the render:

- `nix-shell shell.nix --run 'kustomize build apps/factory8/overlays/librepod > /tmp/f8.yaml && kubeconform
  -strict -ignore-missing-schemas -summary -schema-location default -schema-location
  "https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  /tmp/f8.yaml'` is clean.
- `yq` assertions on `/tmp/f8.yaml`: Role `factory8-worker` PVC verbs `[create, get, delete]`;
  StorageClass `factory8-workspace` with `reclaimPolicy: Delete`, `onDelete: delete`, the provisioner
  above; PVC `factory8-sessions` on `nfs-client`, RWX, 20Gi, in `factory8-sandboxes`; both IngressRoutes
  match `Host(\`factory8-…${BASE_DOMAIN:=libre.pod}\`)`, the viewer lists `oauth2-errors`,
  `oauth2-forwardauth`, `factory8-viewer-token` in that order, the inbox is `websecure`-only; every Service
  selector carries `app.kubernetes.io/component`; the `viewer-*` and `inbox-*` ConfigMaps have `namespace:
  factory8-sandboxes`; the worker's two refs are `optional: true`; the renderer's Role is `traefik.io`
  `middlewares` `[patch, create]` and nothing else; no `${` anywhere but `${BASE_DOMAIN…}`.
- `flux build kustomization factory8 --path apps/factory8/overlays/librepod --local-sources
  GitRepository/flux-system/librepod-apps=./ --dry-run` renders, as the workflow does.
- `bash scripts/check-app-components.sh` still passes (the app declares no shared component).

Live — the issue's "Done when", with the `verify-app` skill's install-and-verify on a dev cluster:

- `kubectl -n factory8-sandboxes get role factory8-worker -o jsonpath='{.rules[?(@.resources[0]=="persistentvolumeclaims")].verbs}'`
  → `[create get delete]`; `kubectl get sc factory8-workspace` as above; `kubectl -n factory8-sandboxes
  get pvc factory8-sessions` → `Bound`.
- Step lifecycle (needs a worker image: until #349 gap 1, a node-imported one — `flux suspend
  kustomization marketplace-factory8` first, because Flux would revert the change on its next reconcile,
  then `kubectl -n factory8 set image deploy/factory8-worker worker=<imported tag>` and patch the
  container's `imagePullPolicy` to `Never`, as `.factory8/worker.yaml` does; resume afterwards): `f8 run`
  on a test issue; while a step runs, `kubectl -n factory8-sandboxes get pvc` shows
  `factory8-<runId>-<stage>` on `factory8-workspace`; after the step it is gone, and `<runId>-<stage>/`
  exists under the sessions folder (visible in the viewer).
- If the executing environment has no dev cluster or no node-imported images, the live checks above are a
  hand-off listing exactly these commands; the local gates are the hard exit criteria.
- Viewer: `curl -sk https://factory8-sessions.<base-domain>/` with no session → the IdP redirect; after
  SSO in a browser → the run's sessions; a call at the Service without the token → 401; `kubectl -n
  factory8-sandboxes get middleware factory8-viewer-token -o yaml` carries `Authorization: Bearer <the
  factory8-viewer token>`; delete the Middleware → it is back within 30 s.
- Inbox: `curl -sk -o /dev/null -w '%{http_code}' https://factory8-inbox.<base-domain>/` → 401; with
  Collie's token → not 401; after the attach procedure, a run waiting on a question shows a card in
  Collie and answering it resumes the run.
- Uninstall removes `factory8-sandboxes`, and with it the rendered Middleware.

## 10. Risks

| Risk | Likelihood | Mitigation |
|---|---|---|
| Without Collie's `FACTORY8_INBOX_TOKEN`, the inbox pod waits and the Kustomization reports `HealthCheckFailed` while everything else runs | certain on installs without Collie | the dependency text and README procedure; §6.3 (B) was the alternative and was rejected; #258 makes the inbox opt-in (§11) |
| `ghcr.io/factory8/{worker,inbox}:0.2.0` unpublished → `ImagePullBackOff` | certain until #349 gap 1 | the worker is there today already; tags follow `spec.version`, so the publishing change needs nothing here |
| Sandbox pods still need node-imported images (`imagePullPolicy: Never` upstream) | certain | out of scope; said in the README |
| `onDelete: delete` frees a step's workspace folder for good | by design | the logs are on `factory8-sessions` (retain) |
| The renderer holds a ServiceAccount token | low | scoped to `patch`/`create` on one Middleware in its own namespace; the viewer and farm containers stay token-less |
| An agentsview bump breaks the farm's `/api/v1/sync` or the `AGENTSVIEW_*` names | low | pinned by digest, Renovate-disabled, bumped by hand |
| Renovate bumps `curlimages/curl` without a `spec.version` move, re-publishing the app artifact under the same tag | occasional | how overlay `images:` behave repo-wide (firefly-iii's curl); accepted |
| A hand-edited token in OpenBao diverges from the Middleware | low | the renderer re-applies within 30 s of the Secret changing, and the reloader restarts the pod too |

## 11. Follow-ups (each its own issue/PR; none block this one)

1. #258 — once optional install-time components exist, make the inbox (and perhaps the viewer) opt-in;
   that removes the Collie readiness coupling.
2. #349 gap 1 — publish the worker, inbox and sandbox images under the `spec.version` tag; make the
   sandbox `imagePullPolicy` configurable upstream.
3. Upstream: default `FACTORY8_PLUGIN` / `FACTORY8_BANDS` in the worker so the two items can go.
4. Optional hardening: a NetworkPolicy admitting only the traefik namespace to the viewer and inbox.
5. Pre-existing, noticed while checking this design (out of scope here): the app's launch tile falls back
   to `https://factory8.<base-domain>`, a host no route serves, because the only IngressRoute in the
   `factory8` namespace (`temporal-web`) carries no `librepod.org/launch` annotation. A
   `librepod.org/launch: "/"` annotation on that route points the tile at the Temporal UI. One line in
   `overlays/librepod/ingressroute.yaml`; fold it into this change or file it separately.

## 12. Decision log (unattended run; all mine to overrule)

| Decision | Call | Why |
|---|---|---|
| Viewer and inbox as base components | §6.1 (A) over optional | #258 is open, so one buildable option; "Done when" says part of the overlay. The issue reserved this for the owner — overrule freely once #258 lands |
| Token Middleware | renderer sidecar with server-side apply over Job / `substituteFrom` / no gate | converges, no bootstrap machinery, keeps upstream's gate |
| Renderer image | `curlimages/curl` over `alpine/k8s` | no kubectl skew window; repo precedent; Renovate-tracked |
| Inbox token owner | Collie's entry (the issue's choice) | one copy, in Collie; the readiness coupling is accepted and documented |
| Collie in `dependsOn` | no | would wedge installs without Collie, like kata and litellm |
| oauth2-proxy in `dependsOn` | yes | the viewer route's middlewares; standard for SSO apps |
| Ship settings | items with upstream defaults; refs stay optional | a cleared answer is an absent key |
| Bands as `type: text` | yes | multi-line JSON |
| `FACTORY8_IMAGES` default tag | `0.2.0` | one convention for all factory8 images |
| Viewer token length | 64 hex | 32 random bytes, Collie's bar for its own token |
| Service ports | 80 → named `http` (8080) | the skill's form; upstream's numbers stay on the container |
| Labels | the skill's two pairs, not upstream's `app:` | two workloads in one namespace need distinct selectors |
| Inbox route `websecure` only | as upstream | the token never crosses plain HTTP |
| README | yes | the Collie procedure is otherwise undocumented |
| agentsview in Renovate | disabled | the farm sidecar's contract |
| `spec.version` | `0.2.0` | new features, nothing breaking |

## Left to the builder

File names inside the components (one multi-document file or several), comment wording, the curl tag
(current 8.x), YAML layout, the README's structure, whether the two IngressRoutes share a file. Keep the
names in §7.
