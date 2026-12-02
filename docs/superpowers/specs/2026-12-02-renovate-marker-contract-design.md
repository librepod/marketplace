# Renovate `# renovate:` marker contract — make the #409 fix durable — Design

**Status:** design written and builder-checked (unattended session — decisions made from issue #394 and the repo,
marked as calls in §10). Builder check: no blocking question; its three gaps (pattern narrowing, stacked markers /
non-ASCII whitespace, advisory-only CI) are folded into §5.1, §5.2 and §6 and logged in §10.
**Date:** 2026-12-02
**Issue:** #394
**Scope:** `scripts/check-renovate-markers.sh` and `scripts/test-check-renovate-markers.sh` (new),
`.github/workflows/validate-apps.yaml`, `.claude/skills/librepod-app/SKILL.md`, `components/README.md` (one line),
`renovate.json5` (comment only). **No file under `apps/` or `components/` changes.**

## 1. Intent

Issue #394 (filed 2026-11-23) reported that in 23 apps Renovate never bumps `spec.version` in
`apps/<app>/metadata.yaml`: a `# serge: notesRepo=…` hint sits between the `# renovate:` marker and `version:`, and
the regex custom manager in `renovate.json5` only allowed whitespace there. Renovate reads a non-match as "nothing to
do", so the bump silently degraded to an image/chart-only PR while the catalog kept advertising the old version.

**The root cause is already fixed on master.** PR #409 (merged 2026-11-25, two days after the issue, same author) took
the issue's "alternative" route: `matchStrings[0]` now tolerates full comment lines between the marker and `version:`
(`(?:#[^\n]*\s+)*`). The fix is verified in production (§3). What #394 leaves open is everything around the fix: the
librepod-app skill never documents the marker contract, nothing in CI would notice the next silent non-match — in a
metadata file *or in the regex itself* — and the issue's "check with the next Renovate run" item was never recorded.
This design closes that out without touching the 23 files.

Why bother now that it works: the failure is silent by construction, the one-off validation #409 used (a PCRE run
described in the PR body) is not repeatable, and the layout convention lives nowhere an app author would read it. The
blind spot lasted from 2026-08-06 to 2026-11-25 and was found by accident; one more hand edit in either direction brings
it back.

## 2. Goals

- Every `# renovate:` marker in a file covered by the regex manager (`apps/*/metadata.yaml`,
  `components/*/component.yaml` — whatever `managerFilePatterns` says) is provably extracted by the current
  `matchStrings`, checked in CI on PRs, on pushes to master and on the weekly sweep — reporting like the sibling
  jobs (§6).
- A marker Renovate would *not* see — a non-comment line between marker and `version:`, no `version:` after it, a
  near-miss spelling, a second marker stacked on one `version:` — turns the check red with file and line named. The
  same check goes red when a future edit of the regex stops matching files that are fine today, or narrows
  `managerFilePatterns` so a metadata or component file drops out of Renovate's sight.
- The librepod-app skill documents the marker: syntax and field order, where it sits relative to `version:`, what the
  regex tolerates, where other hints (`# serge:`) go, and the check to run.
- Record the end-to-end verification that #409 works (the issue's "or the next Renovate run" item).

## Non-goals

- Moving the `# serge:` line in the 23 files (Approach A).
- Changing the regex again, or the grouping / pinning `packageRules` in `renovate.json5`.
- Apps whose overlay pins an image but whose `spec.version` carries no marker at all (netronome, xray-checker,
  factory8, firecrawl): same symptom, different cause, needs per-app datasource decisions — §9.
- The report `scripts/audit-apps.sh` writes (its "Renovate datasource notes" are stale for marketplace-ui and
  immich — §9).
- Renovate's dashboard rendering each `apps/` regex entry twice (all 37 unique files are listed; cosmetic).
- Closing the drift that the blind window left on master for two Helm apps (cert-manager, reflector): Renovate's
  rebased PRs #207 and #144 already carry the `metadata.yaml` bump; merging them closes it.

## Anti-goals

- A check stricter than Renovate's real contract ("only whitespace between") would fail on the 23 files as they
  stand and force the reorder — that is Approach A's tail, not this change.
- A check that passes while Renovate is blind: a regex copied into the script instead of read from `renovate.json5`
  would drift from the config it guards, and a hardcoded file list would drift from `managerFilePatterns`.
- Comment-only churn in `apps/*/metadata.yaml`: `publish-apps.yaml` re-pushes the `:<version>` artifact and
  `:latest` for every app whose `metadata.yaml` changed on master, so a 23-file reorder is 23 re-published version
  tags (new digests, re-signed) for a change that renders nothing differently.
- A check nobody runs: a rule added to `scripts/audit-apps.sh` would never gate a PR (§3.6).

## 3. Established facts (verified against the repo and GitHub, 2026-12-02)

1. `renovate.json5` `customManagers[0]`: `customType: "regex"`,
   `managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/"]`, one `matchString`:
   `# renovate: datasource=(?<datasource>\S+) depName=(?<depName>\S+)(?: registryUrl=(?<registryUrl>\S+))?(?: extractVersion=(?<extractVersion>\S+))?\s+(?:#[^\n]*\s+)*version:\s*"?(?<currentValue>[^"\s]+)"?`.
   The comment block above it records the incident and the comment-line tolerance. The file is JSON5 (unquoted keys,
   `//` comments, trailing commas).
2. Running that exact string as a global `RegExp` over the tree: **37 files carry a marker (33
   `apps/*/metadata.yaml`, 4 `components/*/component.yaml`); 37/37 match, one marker each.** 23 of them still have
   the `# serge:` line between the marker and `version:` — the issue's 23. 15 apps have no marker; six of those say
   so in a comment next to `version:` (frp-operator, gatus, openbao, immich, hermes-agent, remnawave-admin).
3. Production: the first self-hosted Renovate run after #409 merged (2026-11-25T16:39Z) rebased the open PRs to
   include `metadata.yaml` — #210 (remnawave) now touches `apps/remnawave/metadata.yaml` and the overlay; likewise
   #201 baikal, #164 headscale, #170 frpc, #188 flux-operator-mcp, #189 tailscale, #207 cert-manager, #269 traefik,
   #343 vaultwarden. The Dependency Dashboard (#73) has a `regex` section listing all 37 marker files.
4. Residual drift from the blind window: cert-manager `spec.version` `1.20.0` vs chart pin `1.20.3`, reflector
   `10.0.0` vs `10.0.63` (chart-only bumps merged while `spec.version` was invisible). The Kustomize-type apps among
   the 23 are in sync — their image-only PRs were never merged. Neither `check-version-lockstep.sh` check covers
   these two (check 2 is opt-in via `# lockstep:`, check 1 is the system-apps deploy pin).
5. The `# serge:` hints were inserted once, by hand, in 7bd9651 (2026-08-06, "directly below the existing
   `# renovate:` comment"). `.ai/context-script` finds them with `grep -oE '# serge: notesRepo=\S+'` anywhere in
   the file; `ai-review.yaml` runs only on `@askserge` comments and never writes to the repo. Nothing re-stamps the
   hint, so a documented order is enforceable — "the next stamp would re-break it" (PR #409's body) is not a live
   risk.
6. `scripts/audit-apps.sh` generates `docs/design/app-audit.md`; no workflow calls it. The invariants CI *does*
   run as repo-level jobs in `validate-apps.yaml` are `scripts/check-app-components.sh` and
   `scripts/check-version-lockstep.sh`, each with a `scripts/test-<name>.sh` harness that builds a throwaway
   fixture tree (`fail()`, `trap rm`, an `expect_fail <label> <stderr pattern>` helper). `validate-apps.yaml` runs
   on `pull_request` and `push` to master (both with `paths:` filters) and a weekly `schedule`; `scripts/**` is in
   `paths:`, `renovate.json5` is not. The `catalog-categories` and `no-remote-bases` jobs are plain bash on the
   runner; the two script jobs install Nix and run inside `nix-shell shell.nix`.
7. `publish-apps.yaml` triggers on `push` to master for `apps/*/metadata.yaml` and re-pushes `:<spec.version>` and
   `:latest` per changed app (flux push + cosign).
8. Renovate's regex manager runs each `matchString` with the `g` flag and loops `exec` over the whole file; with the
   default `matchStringsStrategy: any` one match yields one dependency, the first named groups it captures.
   `currentValue` is `[^"\s]+` — one token, quotes optional, a trailing comment on the `version:` line is fine
   (firefly-iii has one). Renovate executes patterns with RE2 (`node-re2`, when installed); this pattern uses only
   constructs RE2 and JS treat identically (named groups, non-capturing groups, character classes) **except `\s`**:
   RE2's `\s` is ASCII-only (`\t\n\f\r` and space), JS's also matches `\v` and Unicode spaces. So a Node match over
   a span that contains such a character is a false green, and the script guards against it (§5.1 rule 2).
9. `shell.nix` provides `nodejs_24`, `yq-go`, `jq`; there is no `python3`. Hosted `ubuntu-latest` has Node too, but
   the sibling jobs use `nix-shell`, and `shell.nix` is the repo's pin.

## 4. Approaches

**A. The issue's literal proposal — move the `# serge:` line above `# renovate:` in the 23 files, and check "only
whitespace between".** Rejected. It works, but: (a) 23 `metadata.yaml` edits land on master, so `publish-apps.yaml`
re-pushes 23 versioned artifacts and 23 `latest` tags for a comment — a repo that treats `:<version>` tags as
immutable pays that for a cosmetic change; (b) the strict check would guard a convention the regex no longer needs
and would go red on any future file that legitimately relies on the tolerance; (c) the issue's author chose the regex
route two days later (#409) and that fix is verified in production. The reorder stays what the skill *recommends*
for new apps; it is just not retrofit at a 23-artifact price.

**B. Keep the files; make the real contract durable — chosen.** (1) Skill note; (2) a CI check that runs the
*actual* `matchStrings` from `renovate.json5` against every file matched by its `managerFilePatterns` and fails on
any marker the regex does not extract; (3) `renovate.json5` added to the check's trigger paths so a regex edit runs
it too. No app file changes; guards both directions; turns #409's one-off validation into a repeatable gate.

**C. Run Renovate itself in CI (`renovate --platform=local --dry-run=extract`) and diff the extraction against the
markers.** Rejected as the gate: pulls the Renovate image (hundreds of MB), minutes per run, and the evidence is a
log to parse. The daily self-hosted run stays the end-to-end proof; B reproduces the extraction step (§3.8) in
milliseconds.

Two sub-choices inside B:

- **Where the check lives.** The issue says `scripts/audit-apps.sh`. That script is a report generator no workflow
  runs, so a rule there would never gate anything — the very silence being fixed. New
  `scripts/check-renovate-markers.sh` + harness, wired as a `validate-apps.yaml` job next to `app-components` and
  `version-lockstep`, which is the repo's existing shape for "an invariant that must be red, not silent" (the
  script/test rule in `CLAUDE.md`; `check-version-lockstep.sh` exists for exactly this reason).
- **How the script gets the regex.** Read from `renovate.json5` at run time, never copied. The file is JSON5, so no
  JSON parser: the script takes the JSON string literals inside `matchStrings: [ … ]` and `managerFilePatterns:
  [ … ]` and JSON-decodes each (that also unescapes `\\S`). The check's file set is therefore the config's.

## 5. The change

### 5.1 `scripts/check-renovate-markers.sh` (new)

Bash wrapper in the repo's shape: `#!/usr/bin/env bash`, a usage header, `set -euo pipefail`,
`cd "$(dirname "$0")/.."`. Usage: `bash scripts/check-renovate-markers.sh [<file>…]` — with no arguments it scans
every file under the repo matched by `managerFilePatterns`; explicit paths are checked as given (fixtures in the
harness, a single file locally). Needs `node` on PATH (`nix-shell shell.nix` in CI). The logic runs as a Node
program embedded in the script (heredoc; a sibling `.js` file is the builder's call).

Rules. Each failure prints `::error file=<path>::<message>` (GitHub annotation, as the `catalog-categories` job
does) and the script exits 1; success prints `OK` and one summary line (`renovate markers: 37 files, 37 markers,
all extracted`).

1. **Config readable.** `renovate.json5` must hold a `customType: "regex"` entry with non-empty `managerFilePatterns`
   and `matchStrings`, every pattern in Renovate's `/regex/` form (the only form the script interprets; a glob or a
   negated pattern fails loudly instead of being guessed at); otherwise fail (`no usable regex custom manager found
   in renovate.json5`). A broken read must fail loudly, never scan nothing and pass.
2. **Patterns still cover the tree.** Every `apps/*/metadata.yaml` and `components/*/component.yaml` present must be
   matched by at least one `managerFilePatterns` entry; otherwise fail (`renovate.json5 managerFilePatterns no
   longer covers <file>`). Without this, narrowing the patterns just shrinks the scan set and the check goes green
   while Renovate goes blind — the pattern-side twin of rule 3, in the spirit of `check-version-lockstep.sh`'s
   marker-set guard. The two paths are a floor on the config, not the scan set; the scan set stays
   `managerFilePatterns` × the tree.
3. **Every marker is extracted.** A *marker line* is a line whose comment starts `# renovate: datasource=`. For
   each scanned file, run every `matchString` as a global `RegExp` over the whole content. A marker is *extracted*
   only when some match (a) spans it (marker offset within `[match.index, match.index + match[0].length)`), (b) has
   it as the **first** marker line in that span — a second marker stacked above the same `version:` is swallowed by
   Renovate as a plain comment line, so it is reported unextracted — and (c) spans no whitespace character outside
   RE2's `\s` (`\v`, NBSP, other Unicode spaces; §3.8). Fail per unextracted marker:
   `apps/x/metadata.yaml: line 14: '# renovate:' marker is not extracted by renovate.json5 matchStrings — only
   comment lines may sit between the marker and version:` (for (c): `… whitespace Renovate's regex engine does not
   recognize`).
4. **No blind near-markers.** Any comment line matching `renovate\s*:\s*(datasource|depName)\s*=` (case-
   insensitive) that is not an extracted marker fails: `marker-like comment Renovate will not see`. This catches
   `# renovetes:`, `# renovate :`, a missing space. Prose such as "no renovate annotation — move both by hand" does
   not match and passes (§3.2; the harness pins it).
5. Files matched by `managerFilePatterns` without any marker pass (Helm apps without lockstep, self-built apps —
   by design, see the skill's "Image versions").

Engine: Node `RegExp` with the `g` flag, `matchAll` — the same loop semantics as Renovate's regex manager; no
lookaround or backtracking-sensitive constructs, and the one construct the engines read differently (`\s`) is
guarded by rule 3(c).

### 5.2 `scripts/test-check-renovate-markers.sh` (new)

Per `CLAUDE.md`: self-contained, builds a throwaway tree under `mktemp -d`, `fail()`, `trap 'rm -rf' EXIT`, exit
code + stderr-pattern assertions, `PASS` at the end. The fixture tree carries `scripts/check-renovate-markers.sh`
(copied) and a minimal `renovate.json5` with the real `managerFilePatterns` and `matchStrings[0]`, written as JSON5
(unquoted keys, a trailing comma) so the string extraction is exercised, not bypassed. The decoy `//` comment goes
*inside* the `matchStrings: [ … ]` brackets and contains quotes and brackets — the real file has a comment block
there, and a naive scan for quoted strings returns nothing usable in that shape.

| Fixture | Shape | Expect |
|---|---|---|
| `apps/adjacent/metadata.yaml` | marker directly above `version:` | pass |
| `apps/between/metadata.yaml` | marker, `# serge: notesRepo=a/b`, `version:` — the #394 layout | pass |
| `apps/blank/metadata.yaml` | marker, blank line, `version:` (`\s+`) | pass |
| `apps/trailing/metadata.yaml` | marker, `version: "1.2.3"   # notes` | pass |
| `apps/key-between/metadata.yaml` | marker, `displayName: "X"`, `version:` | fail, names `key-between` and the line |
| `apps/no-version/metadata.yaml` | marker, `displayName: "X"`, nothing after | fail |
| `apps/near-miss/metadata.yaml` | `# renovetes: datasource=docker depName=a/b` above `version:` | fail, `marker-like` |
| `apps/stacked/metadata.yaml` | two markers above one `version:` | fail names the second line only |
| `apps/exotic-ws/metadata.yaml` | marker, a line holding only an NBSP (U+00A0), `version:` — JS `\s` matches it, RE2's does not | fail, `whitespace` |
| `apps/prose/metadata.yaml` | comment "no renovate annotation — move both by hand", no marker | pass |
| `apps/two-markers/metadata.yaml` | one good marker, one with a key between | fail names only the broken line |
| `components/c/component.yaml` | marker + `version:` | pass (component pattern) |
| `apps/unmarked/metadata.yaml` | `version:` without marker | pass |
| config regression | rewrite the fixture `renovate.json5` with the pre-#409 regex (drop `(?:#[^\n]*\s+)*`) | `apps/between` fails, `apps/adjacent` still passes |
| patterns narrowed | rewrite the fixture `managerFilePatterns` to the apps pattern only | fail, `no longer covers components/c/component.yaml` |
| config missing | `renovate.json5` without a regex manager | fail, `no usable regex custom manager` |
| clean tree | all-passing fixtures | exit 0, `OK` |

### 5.3 `.github/workflows/validate-apps.yaml`

- New repo-level job `renovate-markers` (no `if:` — PR, push and schedule), next to `app-components` and
  `version-lockstep`: `actions/checkout@v6`, `cachix/install-nix-action@v31` with `nixpkgs=channel:nixos-26.05`,
  and one `run:` line: `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'`. A comment above the job
  says what it guards (a `# renovate:` marker Renovate cannot see → image-only bump, catalog version stuck) and
  points at #394 / #409. One-line `run:` per the workflow rule in `CLAUDE.md`; no logic in YAML.
- Add `'renovate.json5'` to the `paths:` lists of both `pull_request` and `push`: a regex-only edit must run the
  job. `scripts/**` is already listed; the schedule run covers everything by construction.
- The harness does not run in CI — parity with the sibling checks, whose tests are run locally per their headers.

### 5.4 `.claude/skills/librepod-app/SKILL.md`

In the `metadata.yaml` section, show the marker in the example's `version:` block and add a short note under
Conventions in the skill's ❌/✅ form ("Renovate marker — last comment before `version:`"):

- Syntax and fixed field order: `# renovate: datasource=<docker|github-releases|helm|…> depName=<name>[
  registryUrl=<url>][ extractVersion=<regex>]`; the captured value is the `version:` line (one token, quotes
  optional). Whether an app gets a marker at all is decided by "Image versions" (Kustomize-type: yes; lockstep
  Helm: chart-tracking; non-lockstep Helm and self-built: none) — link, don't repeat.
- Placement: own line, directly above `version:`. The regex tolerates *full comment lines* in between (since #409),
  but other hints — `# serge: notesRepo=…`, which the AI reviewer greps anywhere in the file — go **above** the
  marker. A non-comment line between the two breaks the match and Renovate silently stops tracking the dep.
- The check: `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` fails on a marker Renovate cannot
  see; `validate-apps.yaml` runs it on every PR.
- An existing hint between the marker and `version:` (the 23 files) is **valid — leave it where it is**. The skill
  tells agents to raise apps toward its standard; without this sentence an app audit would "fix" 23 files and
  re-publish 23 artifacts for nothing.
- The example's `version:` block currently says "keep any renovate annotation OFF it" for every app. Showing the
  marker there means rewriting that sentence to say *when* the marker is right (Kustomize-type; lockstep Helm) and
  pointing at "Image versions" for the rest — otherwise the example contradicts itself.
- One sentence in "Shared components" (and a matching line in `components/README.md` next to "Version = native
  version"): the same marker rules apply to `spec.version` in `components/<name>/component.yaml`.

### 5.5 `renovate.json5` (comment only)

One line in the `matchStrings` comment block: `scripts/check-renovate-markers.sh` runs this regex over every marker
file in CI (`validate-apps.yaml`). Builder's call whether it is worth the line.

## 6. Rollout and rollback

Docs, CI and a new script; nothing is deployed and no artifact is re-published. The job is green on master the
moment it lands (37/37 today), so there is no "fix the files first" sequencing. Rollback = revert the PR.

The job reports; it does not block. `master` has no branch protection or ruleset, so no `validate-apps.yaml` job
is a required check today — this one is advisory exactly like `app-components` and `version-lockstep`. Making it
required is a repository-settings action outside this repo and this change (§9).

## 7. Verification

- `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` → `OK`, `37 files, 37 markers, all extracted`.
- `bash scripts/test-check-renovate-markers.sh` → every fixture line `ok`, then `PASS`.
- Regex-side guard: the harness's pre-#409 config case fails `apps/between` and passes `apps/adjacent` — the exact
  #394 state, reproduced.
- Pattern-side guard: the harness's narrowed-patterns case fails on `components/c/component.yaml`.
- Once, by hand, not committed: point the script at a scratch copy of `renovate.json5` carrying the pre-#409 regex
  → the 23 real files fail; restore.
- `renovate-markers` job green on the PR; present and green in the `push` run on master after merge.
- End-to-end, already true and recorded here for the issue: the 2026-11-25 Renovate run rebased #201/#210/#164/#207/
  #269/#343 to include `metadata.yaml`; the dashboard's `regex` section lists all 37 marker files.

## 8. Risks

- **False green if the script's engine diverged from Renovate's.** Same `g`-flag loop; the one engine-sensitive
  construct (`\s`, §3.8) is guarded by rule 3(c); the daily Renovate run remains the end-to-end proof and the
  dashboard's `regex` count the secondary signal.
- **The JSON5 string extraction breaks on a config edit** (a second matchString, fields reordered). The script runs
  *all* matchStrings and unions the matches, and fails loudly when it cannot read the config (rule 1) rather than
  scanning nothing.
- **The near-marker rule flags a deliberate comment.** It requires `renovate:` followed by `datasource=` /
  `depName=`; every prose comment in the tree today lacks that shape (§3.2); the `prose` fixture pins it.
- **Cost.** One more Nix install per `validate-apps` run (~1–2 min), like its siblings; no network beyond Nix.

## 9. Follow-ups (each its own issue/PR, none block this one)

- Kustomize-type apps whose overlay pins an image but whose `spec.version` has no marker — netronome (#222 will be an
  image-only bump), xray-checker, factory8, firecrawl (its marker sits on the overlay's `newTag` line, not on
  `spec.version`). Same partial-bump symptom as #394; needs per-app datasource and tag-format decisions (`v`-prefixed
  tags vs `spec.version`), so not folded in.
- `scripts/audit-apps.sh` "Renovate datasource notes" are stale (marketplace-ui and immich carry no `spec.version`
  marker by design now) — refresh or drop the block.
- cert-manager and reflector are chart==app-version charts without the `# lockstep:` marker that
  `check-version-lockstep.sh` check 2 needs; worth deciding deliberately, separately from #394.
- Optional: run the `scripts/test-*.sh` harnesses that back the `validate-apps.yaml` jobs in CI.
- Repository settings (outside the repo): a ruleset making the `validate-apps.yaml` jobs required checks — today
  none of them blocks a merge.

## 10. Decision log (unattended session; all mine to overrule)

| Decision | Choice | Why |
|---|---|---|
| The 23 files | not reordered | #409 verified in production; a reorder re-publishes 23 version artifacts for a comment; the issue author's own later choice |
| Check location | new `check-renovate-markers.sh` + `validate-apps.yaml` job, not `audit-apps.sh` | `audit-apps.sh` runs nowhere; a check that never runs is the silence being fixed |
| Check rule | "each marker is extracted by the real regex", not "only whitespace between" | tests Renovate's actual contract, is green on today's tree, and guards the regex as well as the files |
| Trigger | add `renovate.json5` to the job's `paths:` | a regex-only edit must run the check |
| Near-marker rule | included | cheap; catches spellings the main rule cannot see |
| *(builder check)* Pattern coverage floor | rule 2: `managerFilePatterns` must still match every `apps/*/metadata.yaml` and `components/*/component.yaml` | otherwise narrowing the patterns shrinks the scan set and the check goes green while Renovate goes blind |
| *(builder check)* "Extracted" precision | rule 3(b)–(c): first marker in the span; no whitespace outside RE2's `\s` in the span | a stacked second marker and `\v`/NBSP are Node matches but not Renovate ones |
| *(builder check)* Blocking status | advisory, like the sibling jobs; required-check ruleset left to §9 | `master` has no required checks; a settings change is not this repo's to make |
| *(builder check)* Skill wording | say existing in-between hints are valid; make the example's "annotation OFF it" sentence conditional | the skill drives app audits; without this, agents would churn the 23 files or read a self-contradictory example |
| Harness in CI | no | parity with the sibling checks |
| Unmarked apps | follow-up, not scope | different cause, per-app datasource decisions |
| Dashboard double entries | ignored | cosmetic; all 37 files listed |
| `docs/DECISIONS_LOG.md` row | none | the sibling CI guards have none; the spec is the record |
