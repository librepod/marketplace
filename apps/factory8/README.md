# Factory8

Factory8 turns a GitHub issue into a pull request: a worker runs each step of a flow as a Claude Code agent
in a Kata sandbox pod on the cluster. Upstream: <https://github.com/factory8/factory8> (`deploy/`).

## What gets deployed

- **Control plane** (`factory8` namespace): Postgres, Temporal with its Web UI, and the shared worker.
- **Data plane** (`factory8-sandboxes` namespace): the namespace, the worker's RBAC, the sandbox Secret,
  StorageClass `factory8-workspace`, PVC `factory8-sessions`, the session viewer and the Collie inbox.

| Host | What | Access |
|---|---|---|
| `temporal.<base-domain>` | Temporal Web UI (the app's launch tile) | SSO |
| `factory8-sessions.<base-domain>` | Session viewer (agentsview): every step's agent session | SSO; Traefik adds the viewer token after sign-in |
| `factory8-inbox.<base-domain>` | Collie inbox: answer a waiting run from the phone | Collie's token only, TLS only |

## Install settings

| Setting | What it is |
|---|---|
| `DB_PASSWORD` | Temporal's Postgres password. Generated once per install. |
| `GH_TOKEN` | Classic PAT with `repo` scope, used inside the sandboxes (read the issue, push, open the PR). Required. |
| `ANTHROPIC_BASE_URL` | Anthropic-compatible gateway the sandboxes call. Defaults to the in-cluster LiteLLM. |
| `ANTHROPIC_AUTH_TOKEN` | Key for that gateway (e.g. a LiteLLM virtual key). Required. |
| `FACTORY8_IMAGES` | JSON map of repository URL → sandbox image. Required. |
| `FACTORY8_MODEL` | Model the author agents use. |
| `FACTORY8_REVIEW_MODEL` | Model the reviewer agents use (may equal the author model). |
| `FACTORY8_PLUGIN` | Plugin repository whose skills the ship flow loads. Optional: the basic issue → PR flow does not use it. |
| `FACTORY8_BANDS` | Model and effort per ship-flow band (JSON, six bands). Optional, like `FACTORY8_PLUGIN`. |
| `FACTORY8_VIEWER_TOKEN` | Bearer token the session viewer requires. Generated once per install. |

**Adding a repository:** add an entry `"https://github.com/<owner>/<repo>": "<sandbox image>"` to
`FACTORY8_IMAGES`. A repository without an entry cannot run.

## Storage

- `factory8-workspace` (nfs-subdir, `reclaimPolicy: Delete`, `onDelete: delete`): each step's workspace
  PVC. The worker deletes the PVC when the step ends, and its folder goes with it.
- `factory8-sessions` (nfs-client, RWX): every step's session log, under `<runId>-<stage>/`. Kept; the
  viewer and the inbox mount it read-only.

## Collie inbox

The inbox answers only to Collie's `FACTORY8_INBOX_TOKEN`, so it needs the collie app and one setup:

1. Make a token of 32 random bytes or more: `openssl rand -hex 32`.
2. Add it to Collie's settings as the custom variable `FACTORY8_INBOX_TOKEN` and wait for Collie to restart
   (saving its settings restarts it).
3. Attach the inbox and restart Collie:

   ```sh
   kubectl -n collie exec deploy/collie -- collie durable attach factory8 --url https://factory8-inbox.<base-domain> --token-env FACTORY8_INBOX_TOKEN
   kubectl -n collie rollout restart deploy/collie
   ```

Keep the variable in Collie's settings: it is the copy the inbox reads. Until it exists the inbox pod
waits and the app's Kustomization reports not Ready, while everything else runs.

## Image tags

`ghcr.io/factory8/{worker,inbox,sandbox}` are tagged with `spec.version` from `metadata.yaml`, and are not
published yet (#349 gap 1): a fresh install shows `ImagePullBackOff` on the worker and the inbox until they
are. Sandbox pods also need their images imported on the node — upstream pins `imagePullPolicy: Never`.
