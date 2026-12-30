# 🏪 LibrePod Marketplace

OCI-based app marketplace for self-hosted Kubernetes clusters. Each app is
published as an individual OCI artifact, deployed via FluxCD GitOps, and
configured through a private Gogs repository on the user's cluster.

---

## 🏗️ Architecture

```mermaid
flowchart TB
    subgraph PUBLIC["📦 Public Repository (GitHub)"]
        direction TB
        APPS["apps/*/\nKustomize base + overlays\nmetadata.yaml"]
        INFRA["infrastructure/\nCluster orchestration\nDependency wiring"]
        CI[".github/workflows/\npublish-apps.yaml\npublish-bootstrap.yaml"]
    end

    subgraph REGISTRY["🖼️ OCI Registry (ghcr.io)"]
        direction TB
        BOOT["oci://.../marketplace/bootstrap\nThin orchestration layer"]
        APP_ART["oci://.../marketplace/apps/<name>\nIndividual app artifacts"]
    end

    subgraph CLUSTER["☸️ User Cluster"]
        direction TB
        FLUX["FluxCD"]
        GOGS["Gogs\n(Private Git Repo)"]
        APPS_RUNNING["Running Apps"]

        FLUX -->|"pull bootstrap"| BOOT
        FLUX -->|"pull app artifacts"| APP_ART
        FLUX -->|"watch manifests"| GOGS
        GOGS -->|"reconcile"| APPS_RUNNING
    end

    CI -->|"flux push artifact"| REGISTRY
    PUBLIC -->|"triggers"| CI
```

### How it works

1. **Bootstrap** — User applies a single `OCIRepository` + `Kustomization` pointing
   at the bootstrap artifact. FluxCD pulls it and starts deploying system
   infrastructure (Traefik, cert-manager, Gogs, etc.).
2. **Gogs init** — A Kubernetes Job bootstraps a private `user-apps`
   repository on the local Gogs instance and creates auth credentials for Flux.
3. **User-apps wiring** — Flux begins watching the private Gogs repo. All
   user app state lives there as standard Kubernetes and Flux manifests.
4. **App installation (git-first)** — User copies template manifests from
   `metadata.yaml` into the Gogs repo, fills in their domain and secrets,
   commits. Flux detects the change, pulls the app's OCI artifact, and deploys.

---

### TLS / IngressRoute Convention

All apps expose HTTP via Traefik `IngressRoute` resources. TLS certificates are
handled by Traefik's default certificate store — apps do **not** configure `tls:`
blocks on their IngressRoutes unless they need a specific cert resolver or custom
TLS options. The default certificate is provisioned by cert-manager and applied
cluster-wide via Traefik's TLS store.

---

## 📂 Repository Structure

```
.
├── apps/                          # 📱 Application definitions
│   ├── traefik/                   # System app (ingress controller)
│   │   ├── base/                  #   Kustomize base manifests
│   │   ├── overlays/librepod/     #   LibrePod-specific overlay
│   │   └── metadata.yaml          #   App metadata + install templates
│   ├── gogs/                      # System app (private Git hosting)
│   │   ├── base/
│   │   ├── components/
│   │   │   ├── postgres/          #   PostgreSQL sidecar component
│   │   │   └── repo-init/         #   User-apps repo bootstrap
│   │   ├── overlays/librepod/
│   │   └── metadata.yaml
│   ├── vaultwarden/               # User-installable app
│   │   ├── base/
│   │   ├── overlays/librepod/
│   │   └── metadata.yaml
│   └── ...
├── clusters/                      # 🔵 FluxCD cluster definitions
│   └── librepod/
│       ├── flux-system/           #   Flux operator/instance config
│       ├── system-apps.yaml       #   System apps Kustomization
│       └── system-configs.yaml    #   System configs Kustomization
├── infrastructure/                # ⚙️ Infrastructure orchestration
│   ├── system-apps/               #   OCIRepository + Kustomization per system app
│   │   ├── kustomization.yaml     #   Lists all system app resources
│   │   ├── traefik.yaml
│   │   ├── gogs.yaml
│   │   └── ...
│   ├── user-apps-source/          #   Private Gogs repo wiring
│   │   ├── gitrepository.yaml     #   GitRepository pointing at Gogs
│   │   └── user-apps.yaml         #   Kustomization watching Gogs repo
│   └── system-configs/            #   Cluster-wide configuration
├── .github/workflows/             # 🔄 CI pipelines
│   ├── publish-apps.yaml          #   Publish per-app OCI artifacts
│   └── publish-bootstrap.yaml     #   Publish bootstrap OCI artifact
└── scripts/
    └── generate-catalog.sh        # 📋 Catalog generator (CI runs it; catalog.yaml is never committed)
```

---

## 🚀 Bootstrap a Cluster

### Prerequisites

- A k3s (or similar) Kubernetes cluster
- FluxCD installed (`flux` CLI or flux-operator)

### Apply bootstrap manifests

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: marketplace-bootstrap
  namespace: flux-system
spec:
  interval: 10m
  url: oci://ghcr.io/librepod/marketplace/bootstrap
  ref:
    tag: "latest"
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: marketplace-bootstrap
  namespace: flux-system
spec:
  interval: 10m
  sourceRef:
    kind: OCIRepository
    name: marketplace-bootstrap
  path: ./clusters/librepod
  prune: true
  postBuild:
    substitute:
      BASE_DOMAIN: "your-domain.com"
```

FluxCD will pull the bootstrap artifact and begin deploying system apps
following the dependency chain:

```
step-certificates → step-issuer → traefik
                                → cert-manager
nfs-provisioner (independent)
gogs (depends on nfs-provisioner + traefik)
casdoor, oauth2-proxy, wg-easy, whoami (various dependencies)
frpc — temporarily removed from system apps; requires FRP auth token that shouldn't be in git. Will return as a user app once LibrePort integration provides automated token provisioning.
```

---

## 🔑 First Run: Claim Your Device

A fresh LibrePod is set up from a browser, on the device's own address. Once the
system apps are up, open `http://<device-ip>` — on a LibrePod OS device,
`http://<device-name>.local` works too.

1. **Get the setup code.** Only someone with access to the device can read it —
   that is what makes you the owner. On a LibrePod OS device it is printed on
   the sticker. On any other cluster, read it from the log:

   ```bash
   kubectl -n marketplace-ui logs deploy/marketplace-ui | grep "setup code"
   ```

2. **Claim the device** with the code. That is all it takes.
3. **Create your account** — the one you sign in with every day
   (`<name>@<your-domain>`). Its password is the only one you need; the
   machine-generated admin credentials stay inside the device. You become a
   member of the `librepod/admins` group.
4. **Choose how your devices reach it by name:** set up WireGuard (the wizard
   installs it and gives you a QR code), or bring your own (Tailscale/Headscale,
   a tunnel, or your own DNS for `<your-domain>` and `*.<your-domain>`).
5. **Trust the root certificate** the wizard offers, then open
   `https://<your-domain>` and sign in with your account. That first sign-in
   finishes setup; from then on the raw IP address only points to the domain.

**Cloud servers and shared networks.** The wizard runs over plain http. On a
server with a public IP, use `https://<device-ip>` instead (one certificate
warning — the root CA isn't trusted yet), or an SSH tunnel:
`ssh -L 8080:<device-private-ip>:80 you@<device-public-ip>`, then open
`http://127.0.0.1:8080`.

**Lost a password or a VPN key, or abandoned setup?** `reset-onboarding` gives a new setup code (on a LibrePod OS device, the sticker's code again) and reopens the wizard. It keeps your account, apps, app data, VPN peers and every machine credential. To recover a forgotten password: run it, enter the new code, keep your username, and set a new password.


```bash
kubectl -n marketplace-ui exec deploy/marketplace-ui -- reset-onboarding
```

---

## 🌐 Remote Access

LibrePod clusters are accessed remotely via WireGuard VPN, tunneled through
FRP (Fast Reverse Proxy). This is currently the only communication path to a
LibrePod cluster — all app UIs, SSH, and management happen over the VPN.

### Architecture

```
User device (phone/laptop)
    ↕ WireGuard tunnel (UDP 51820)
wg-easy (k8s pod, provides WireGuard + web UI)
    ↕ k8s cluster network
frpc (k8s deployment, hostNetwork — temporarily user-managed)
    ↕ FRP tunnel
FRP server (LibrePort or custom)
    ↕ Public internet
```

### Components

| Component | Type | Description |
|-----------|------|-------------|
| **wg-easy** | Catalog app | WireGuard VPN server with web UI for managing peers and generating client configs; the first-run setup wizard offers to install it |
| **frpc** | ~~System app~~ *Temporarily user-managed* | FRP client running as a k8s Deployment with `hostNetwork: true`. Tunnels SSH (TCP 22) and WireGuard (UDP 51820) through an FRP server. Removed from system apps pending LibrePort integration — requires per-cluster FRP auth token that shouldn't be committed to git. Will return as a user-installable app. |
| **FRP server** | External | LibrePort or custom FRP server. Users can substitute their own tunnel solution (ngrok, cloudflared, etc.) |

### Internal DNS

All internal services (e.g. `casdoor.librepod.dev`, `wg-easy.librepod.dev`) are
resolved by CoreDNS using a `rewrite` + `forward` pattern that dynamically maps
custom zones to the Traefik ingress controller — no hardcoded IPs required.

```
CoreDNS custom zone (librepod.dev:53)
  → rewrite query: app.librepod.dev → traefik.traefik.svc.cluster.local
  → forward to kube-dns (10.43.0.10)
  → kubernetes plugin resolves to Traefik's ClusterIP
  → answer auto rewrites response back to app.librepod.dev
```

This works identically for in-cluster pods and WireGuard VPN clients, since
wg-easy pushes CoreDNS (`10.43.0.10`) as the DNS server to all VPN peers.

---

## 📲 Installing a User App

Phase 1 is **git-first** — no installer UI. To install an app:

1. Find the app's `metadata.yaml` in `apps/<name>/metadata.yaml`
2. Copy the template manifests from the `templates` section
3. Replace placeholders (`${BASE_DOMAIN}`, `${ADMIN_TOKEN}`, etc.)
4. Commit the files into the private Gogs `user-apps` repo under
   `apps/<name>/`
5. Update the root `kustomization.yaml` to include `apps/<name>/`
6. Push to Gogs — Flux detects the change and deploys

Example for Vaultwarden:

```yaml
# apps/vaultwarden/source.yaml (in Gogs repo)
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: marketplace-vaultwarden
  namespace: flux-system
spec:
  interval: 10m
  url: oci://ghcr.io/librepod/marketplace/apps/vaultwarden
  ref:
    tag: "1.35.2"
```

```yaml
# apps/vaultwarden/release.yaml (in Gogs repo)
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: marketplace-vaultwarden
  namespace: flux-system
spec:
  interval: 10m
  targetNamespace: vaultwarden
  sourceRef:
    kind: OCIRepository
    name: marketplace-vaultwarden
  path: ./overlays/librepod
  prune: true
  wait: true
  postBuild:
    substitute:
      BASE_DOMAIN: "your-domain.com"
```

---

## 🖼️ App Catalog

### System Apps (deployed by bootstrap)

| App | Description |
|-----|-------------|
| 🌐 Traefik | Cloud-native edge router and load balancer |
| 🔒 cert-manager | TLS certificate management |
| 🔑 step-certificates | Private certificate authority |
| 📋 step-issuer | cert-manager ACME issuer backed by step-ca |
| 💾 nfs-provisioner | NFS dynamic storage provisioning |
| 🐙 Gogs | Self-hosted Git service (private config repo) |
| 🚪 Casdoor | SSO / identity provider |
| 🛡️ oauth2-proxy | OAuth2 reverse proxy |
| 📡 wg-easy | WireGuard VPN management UI |
| 🔗 frpc | ~~System app~~ FRP client for remote access tunneling — *temporarily removed, pending LibrePort integration* |
| 👤 whoami | Debug / test ingress service |

### User-Installable Apps (per-app OCI artifacts)

| App | Description |
|-----|-------------|
| 🗝️ Vaultwarden | Bitwarden-compatible password manager |
| 🤖 open-webui | ChatGPT-style web UI |
| 📁 Seafile | Self-hosted file sync and share |
| ✍️ obsidian-livesync | Obsidian note sync via CouchDB |
| 🧠 litellm | LLM proxy gateway |
| 📅 baikal | CalDAV/CardDAV server |

---

## 🔄 CI / Publishing

### Per-App Publishing

**Trigger:** Push to `master` changing files under `apps/*/`

```mermaid
flowchart LR
    PUSH["git push"] --> DETECT["Detect changed apps"]
    DETECT --> PUBLISH["flux push artifact"]
    PUBLISH --> REGISTRY["ghcr.io/.../marketplace/apps/&lt;name&gt;:&lt;version&gt;"]
    PUBLISH --> LATEST["ghcr.io/.../marketplace/apps/&lt;name&gt;:latest"]
```

All apps with a `metadata.yaml` are published — no distinction between system
and user apps in the pipeline. The version is read from `metadata.yaml`.

### Bootstrap Publishing

**Trigger:** Push to `master` changing `clusters/**` or `infrastructure/**`

Publishes a thin orchestration artifact containing:

- `clusters/` — FluxCD cluster definitions (`system-apps.yaml`, `system-configs.yaml`)
- `infrastructure/system-apps/` — One `OCIRepository` + `Kustomization` per system app
- `infrastructure/user-apps-source/` — GitRepository + Kustomization CR wiring Flux to the private Gogs repo
- `infrastructure/system-configs/` — Cluster-wide configuration

No app code is bundled. All apps (system and user) are fetched at runtime via
their individual OCI artifacts.

**Stable releases:** cut automatically. Every successful publish on `master`
runs a version classifier over the system-app pin changes since the last
release tag and cuts the next release at the **highest bump level seen** — any
pin patch bump → patch, any pin minor/major bump → minor/major, an added or
removed system app → minor, rollbacks and non-semver changes → patch (flagged
in the tag annotation). Release tags are annotated with the pin-diff summary
(`git tag -l -n9 'marketplace-bootstrap-v*'` to read them), so the version
level is a risk signal: patch = safe to take on production without review,
minor/major = read the annotation first. Manual dispatch of the *Release
Bootstrap Artifact* workflow remains for deliberate overrides (e.g. milestone
majors). Production clusters pin a fixed `X.Y.Z` version (configured in the
os repo); `latest` remains the rolling dev stream, and `pr-<N>` artifacts are
published per PR for testing.

---

## 🏷️ Labeling Convention

All marketplace-managed resources carry standard labels:

```yaml
labels:
  marketplace.io/managed: "true"
  marketplace.io/app: "<app-name>"
  marketplace.io/version: "<version>"
```

---

## 🔄 Recovery After Cluster Rebuild

1. Restore Gogs PVC or backup of the private repo
2. Apply the bootstrap manifests (same as initial setup)
3. Flux reconciles infrastructure, Gogs comes up with existing data
4. Init job detects existing repo, skips creation, recreates auth Secret
5. Flux connects to the restored Gogs repo and redeploys all apps

---

## 🗺️ Roadmap

| Phase | Status | Description |
|-------|--------|-------------|
| ✅ Phase 1 | **Complete** | OCI-first bootstrap, per-app artifacts, git-first install, Gogs private repo |
| 🔲 Phase 2 | Planned | Marketplace installer UI/API, automatic BASE_DOMAIN injection |
| 🔲 Phase 3 | Planned | Community app submissions, validation pipeline, expanded catalog |

---

## 🛠️ Development

A development Kubernetes cluster is available for testing. See
[FLUX_WORKFLOW.md](docs/FLUX_WORKFLOW.md) for the full developer workflow
including validating manifests locally, diffing against the live cluster,
and testing from feature branches.

The maintainer tracks issues with [beads](https://github.com/steveyegge/beads) (`bd`) on a
private Dolt server; contributors don't need it and can skip this. Maintainers run once per clone:

```bash
git config core.hooksPath scripts/git-hooks
```

`bd` trusts a Dolt server separately for each worktree path, so it refuses to
connect from a new git worktree. The `post-checkout` hook copies the main
checkout's trust to every new worktree (it needs `jq`). On a new machine, confirm
the server once in the main checkout with
`BEADS_DOLT_SERVER_HOST=<host> bd dolt status`.
