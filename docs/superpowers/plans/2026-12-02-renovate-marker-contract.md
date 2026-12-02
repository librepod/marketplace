# Renovate `# renovate:` Marker Contract Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A CI gate that runs the *actual* `matchStrings` from `renovate.json5` over every file its `managerFilePatterns` cover and goes red on any `# renovate:` marker Renovate cannot see, plus the skill/README wording that stops the next author from creating one.

**Architecture:** One bash script (`scripts/check-renovate-markers.sh`) wraps a Node program embedded as a quoted heredoc — the repo's "multi-line logic in `scripts/`, one `run:` line in YAML" rule. The Node program reads the regex custom manager out of `renovate.json5` (JSON5 string-literal scan, never a copied regex), derives the scan set from `managerFilePatterns` with Renovate's own `/…/`-predicate semantics, and replays Renovate's `g`-flag `exec` loop. A throwaway-tree harness pins every rule. A new `validate-apps.yaml` job runs it; `renovate.json5` joins that workflow's `paths:` so a regex-only edit is gated too.

**Tech Stack:** Bash, Node 24 (`nodejs_24` in `shell.nix`; no new dependency), GitHub Actions (`cachix/install-nix-action@v31`, `nix-shell shell.nix`).

**Spec:** `docs/superpowers/specs/2026-12-02-renovate-marker-contract-design.md`

## Global Constraints

- **No file under `apps/` or `components/` changes** (spec § "Scope"). The 23 files with a `# serge:` line between marker and `version:` stay as they are.
- `renovate.json5` gets a comment only — `matchStrings`, `managerFilePatterns`, `packageRules` untouched.
- The regex and file patterns are **read from `renovate.json5` at run time, never copied** into the script or harness (spec Anti-goals). The harness's fixture `renovate.json5` is the one place the real values appear as literals, because the harness has no repo to read.
- Script shape per `CLAUDE.md`: `#!/usr/bin/env bash`, usage header, `set -euo pipefail`, `cd "$(dirname "$0")/.."`. Harness shape per the siblings: `mktemp -d`, `fail()`, `trap 'rm -rf "$TMP"' EXIT`, `expect_fail <label> <stderr pattern>`, `PASS`.
- Workflow rule per `CLAUDE.md`: the job is one `run:` line, no logic in YAML; no new dependency, no Docker image, no network beyond Nix.
- Failure output is a GitHub annotation per failure — `::error file=<path>::<message>` on stderr — and exit 1; success prints `OK` and one summary line `renovate markers: <n> files, <m> markers, all extracted` (spec §5.1).
- Exact failure messages (spec §5.1; the harness greps for the quoted fragments):
  - rule 1: `no usable regex custom manager found in renovate.json5`
  - rule 2: `renovate.json5 managerFilePatterns no longer covers <file>`
  - rule 3: `<file>: line <n>: '# renovate:' marker is not extracted by renovate.json5 matchStrings — only comment lines may sit between the marker and version:`; for the exotic-whitespace case the tail is `… — whitespace Renovate's regex engine does not recognize`
  - rule 4: `<file>: line <n>: marker-like comment Renovate will not see`
- Expected on today's tree: `OK` / `renovate markers: 37 files, 37 markers, all extracted` (spec §3.2, reproduced 2026-12-02).
- Public-repo privacy: no personal hostnames, IPs or domains anywhere.
- Never merge; never push to `master`.

## Review Focus

Spec-implied inputs no task's happy path exercises, most likely to bite first; each has its test added to the owning task below.

1. **A second `managerFilePatterns` in the config** (`kustomize:`, `flux:` managers in the real `renovate.json5` all carry one). A reasonable person expects the check to read *the regex manager's* list, not the first array named `managerFilePatterns` in the file. → Task 1 fixture config carries a decoy `kustomize.managerFilePatterns` **before** `customManagers`; if the script picked it, the floor rule would fail every `apps/*/metadata.yaml` and the clean-tree case would be red.
2. **Marker offset vs line start.** The match begins at `#`, the line begins at its indentation. Expect the script to compare the `#`'s offset, not column 0 — otherwise every indented marker is "not extracted". → Task 1 `adjacent` fixture is indented two spaces and must pass.
3. **A misspelled marker word** (`# renovetes: datasource=…`) — spec §5.2 expects it caught, but the spec's literal rule-4 regex (`renovate\s*:`) cannot see a typo *inside* the word. Expect any `# renov<anything>: datasource=`/`depName=` to be flagged. → Task 1 `near-miss` fixture, plus `near_miss_variants` on `renovate :`, `renovate:depName` and `Renovate:`.
4. **`//` comments *inside* the `matchStrings: [ … ]` brackets** containing quotes and brackets (the real file has them). Expect the string scan to skip them, not return `"not a pattern"`. → Task 1 fixture config has a decoy comment with quotes, brackets and a `# renovate:` marker inside the array; `serge_between_passes` and `clean_tree_passes` pin it: a scan that returned the decoy as a string would match nothing, and `adjacent` itself would go red.
5. **Pattern flags and forms Renovate accepts but this script does not.** Renovate: `/body/`, `/body/i`, `!…` negation, or a glob. Expect `/body/i` to work and everything else to fail *loudly* (rule 1), never to shrink the scan set silently. → Task 1 `pattern_flag_i_passes` and `pattern_glob_fails_loudly`.

---

### Task 1: `scripts/check-renovate-markers.sh` + `scripts/test-check-renovate-markers.sh`

Built test-first as one task: the script is the deliverable, the harness is its test, and a reviewer could not reject one while approving the other.

**Files:**
- Create: `scripts/check-renovate-markers.sh`
- Create: `scripts/test-check-renovate-markers.sh`
- Test: `scripts/test-check-renovate-markers.sh` (self-contained; run with `bash`, needs `node` on PATH)

**Interfaces:**
- Consumes: `renovate.json5` (read at run time); `node` on PATH.
- Produces: `bash scripts/check-renovate-markers.sh [<file>…]` → exit 0 with `OK` + summary on stdout, or exit 1 with `::error file=…::…` lines on stderr. With no arguments, scans every repo file matched by `managerFilePatterns`; with explicit paths, checks exactly those (used by the harness for single-file cases; rule 2's floor is skipped in that mode — the implementer's call per spec §5.1 "checked as given").
- Produces for Task 2: the `run:` line `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'`.

- [ ] **Step 1: Write the harness skeleton and the fixture tree** in `scripts/test-check-renovate-markers.sh`, mirroring `scripts/test-check-version-lockstep.sh` (header with the run line `nix-shell shell.nix --run 'bash scripts/test-check-renovate-markers.sh'` and "Needs node on PATH"; `REPO_ROOT`, `TMP`, `trap`, `fail()`). `new_tree()` creates `$TMP/tree` with `scripts/check-renovate-markers.sh` copied in, one `metadata.yaml` per fixture app below, `components/c/component.yaml`, and a `renovate.json5` **written as JSON5** — unquoted keys, a trailing comma inside each array, and the decoys Review Focus 1 and 4 describe:

  ```
  kustomize: { managerFilePatterns: ["/apps/.*/overlays/.*/kustomization\\.ya?ml/",], },   // decoy: appears BEFORE customManagers
  customManagers: [{ customType: "regex",
    managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",],
    matchStrings: [
      // decoy: "not a pattern" with [brackets] and "# renovate: datasource=x depName=y"
      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+)(?: registryUrl=(?<registryUrl>\\S+))?(?: extractVersion=(?<extractVersion>\\S+))?\\s+(?:#[^\n]*\s+)*version:\s*"?(?<currentValue>[^"\s]+)"?",
    ], },]
  ```

  (`matchStrings[0]` is copied verbatim from `renovate.json5` — double backslashes, as in that file; the script JSON-decodes them.) Fixtures, each a minimal `spec:` block with the marker lines two-space indented like the real files (write the U+00A0 line with `node -e 'process.stdout.write("\u00a0")'`, never as a literal character in the heredoc):

  | app dir | content between marker and `version:` | expectation |
  |---|---|---|
  | `adjacent` | nothing | pass |
  | `between` | `# serge: notesRepo=sabre-io/Baikal` | pass (the #394 layout) |
  | `blank` | an empty line | pass |
  | `trailing` | nothing; `version: "6.7.9"   # tracks fireflyiii/core` | pass |
  | `key-between` | `displayName: "X"` | fail rule 3 |
  | `no-version` | `displayName: "X"`, then EOF | fail rule 3 |
  | `near-miss` | `# renovetes: datasource=docker depName=a/b` **instead of** a marker | fail rule 4 |
  | `stacked` | a second `# renovate: datasource=docker depName=a/two` line | fail rule 3 on the **second** line only |
  | `exotic-ws` | a line holding only U+00A0 | fail rule 3, `whitespace` |
  | `prose` | no marker; comments `# … no renovate annotation — move both` / `# … a datasource=helm one would …` | pass |
  | `two-markers` | marker + `version:`, then `other:` with marker + `displayName: "X"` + `version:` | fail rule 3 on the second marker only |
  | `unmarked` | `version: "1.0.0"` and nothing else | pass |
  | `components/c` | marker + `version: "v1.104.2"` | pass |

- [ ] **Step 2: Write the test functions and the runner list.** `run()` cds into `$T`, runs `bash scripts/check-renovate-markers.sh` (or `… "$T/<file>"` for explicit-file cases), captures `RC`/`$TMP/out`/`$TMP/err`. Reuse the sibling's `expect_fail <label> <stderr pattern>`. Write one function per case:

  - `clean_tree_passes` — fresh tree, then `rm -rf` the six failing fixtures (`key-between no-version near-miss stacked exotic-ws two-markers`); expect `RC=0`, `^OK$` in out, and out matching `renovate markers: 5 files, 5 markers, all extracted` (adjacent, between, blank, trailing, components/c — `unmarked` and `prose` carry no marker).
  - `key_between_fails` — `expect_fail key_between "apps/key-between/metadata.yaml: line 2: '# renovate:' marker is not extracted"`.
  - `no_version_fails` — `expect_fail no_version "apps/no-version/metadata.yaml: line 2: .*not extracted"`.
  - `serge_between_passes` — explicit file: `bash scripts/check-renovate-markers.sh apps/between/metadata.yaml` → `RC=0`.
  - `blank_line_between_passes` — explicit file on `apps/blank/metadata.yaml` → `RC=0`.
  - `trailing_comment_passes` — explicit file on `apps/trailing/metadata.yaml` → `RC=0`.
  - `near_miss_fails` — `expect_fail near_miss "apps/near-miss/metadata.yaml: line 2: marker-like comment Renovate will not see"`.
  - `near_miss_variants` — for each of `# renovate : datasource=docker depName=a/b`, `# renovate:depName=a/b`, `# Renovate: datasource=docker depName=a/b` written over `apps/near-miss`'s line 2: `expect_fail` on `marker-like`. (The last one matters: the real `matchStrings` has no `i` flag, so a capitalised marker is invisible to Renovate too — `markerAt` is case-sensitive on purpose.)
  - `stacked_fails_on_second_line_only` — run; `RC=1`; `grep -c 'not extracted' err` = 1; err matches `apps/stacked/metadata.yaml: line 3:` and does **not** match `line 2:`.
  - `exotic_whitespace_fails` — `expect_fail exotic_ws "apps/exotic-ws/metadata.yaml: line 2: .*whitespace Renovate's regex engine does not recognize"`.
  - `prose_passes` — explicit file on `apps/prose/metadata.yaml` → `RC=0`.
  - `two_markers_names_only_broken` — run; `RC=1`; exactly one `not extracted` line; it names `apps/two-markers/metadata.yaml: line 5:`.
  - `unmarked_passes` — explicit file on `apps/unmarked/metadata.yaml` → `RC=0`.
  - `component_passes` — explicit file on `components/c/component.yaml` → `RC=0`.
  - `config_regression_pre409_regex` — rewrite `$T/renovate.json5` with `node -e` (`readFileSync`/`replace`/`writeFileSync`, not `sed` — the backslashes fight it), replacing the JSON-string form `\\s+(?:#[^\\n]*\\s+)*version:` with `\\s+version:` — the fixture's decoy comment also quotes the group, so a bare replace on the group alone would edit the comment and leave the regex intact; expect `RC=1`; err names `apps/between` **and** `apps/blank` (both relied on the comment/whitespace tolerance); err does **not** name `apps/adjacent`.
  - `patterns_narrowed_fails` — rewrite `$T/renovate.json5` removing `, "/components/.*/component\\.yaml/"` (same `node -e` technique); `expect_fail patterns_narrowed "managerFilePatterns no longer covers components/c/component.yaml"`.
  - `config_without_regex_manager_fails` — `printf '{ extends: ["config:recommended"], }\n' > $T/renovate.json5`; `expect_fail no_manager "no usable regex custom manager found in renovate.json5"`.
  - `pattern_flag_i_passes` — change the apps pattern to `/apps/.*/metadata\\.yaml/i`; `RC=0` on a clean tree.
  - `pattern_glob_fails_loudly` — change the apps pattern to `apps/**/metadata.yaml` (no slashes); `expect_fail glob "no usable regex custom manager found in renovate.json5"`.

  Runner at the bottom, sibling-style: `for t in …; do "$t"; echo "ok $t"; done; echo PASS`.

- [ ] **Step 3: Run the harness, expect failure.**
  Run: `bash scripts/test-check-renovate-markers.sh`
  Expected: `FAIL:` immediately — `scripts/check-renovate-markers.sh: No such file or directory` (the copy in `new_tree` fails).

- [ ] **Step 4: Implement `scripts/check-renovate-markers.sh`.** Header per Global Constraints; `command -v node >/dev/null || { echo "::error::node is required (nix-shell shell.nix provides it)" >&2; exit 1; }`; then `node - "$@" <<'NODE' … NODE` with the program below. Quoted heredoc only — the `matchStrings` body must arrive byte-for-byte. Program (`process.argv.slice(2)` = explicit files, empty = scan mode):

  - **Config (rule 1).** `stripComments(src)` removes `//` and `/* */` outside string literals. Find every `customType\s*:\s*"regex"` in the stripped source; for each, walk back to its enclosing `{` and forward to its matching `}`; take that object's text. Require exactly one; collect `managerFilePatterns` and `matchStrings` via `arrayStrings(objText, key)`: find `key\s*:\s*\[`, then tokenise forward — `"…"` strings (honouring `\` escapes, decoded with `JSON.parse`, which also unescapes `\\S`), `//`/`/* */` comments skipped, nested `[`/`]` counted, stop at depth 0. Both arrays non-empty; else `fail("::error::renovate.json5: no usable regex custom manager found in renovate.json5")` (exit 1).
  - **Patterns → predicates.** Each pattern must match `/^\/(.*)\/(i?)$/`: a leading `/`, a greedy body (so a body containing `/` survives, e.g. `/apps\/.*\/metadata\.yaml/`), and a closing `/` optionally followed by `i` — Renovate's `isRegexMatch` (`^!?\/` … `\/i?# Renovate `# renovate:` Marker Contract Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A CI gate that runs the *actual* `matchStrings` from `renovate.json5` over every file its `managerFilePatterns` cover and goes red on any `# renovate:` marker Renovate cannot see, plus the skill/README wording that stops the next author from creating one.

**Architecture:** One bash script (`scripts/check-renovate-markers.sh`) wraps a Node program embedded as a quoted heredoc — the repo's "multi-line logic in `scripts/`, one `run:` line in YAML" rule. The Node program reads the regex custom manager out of `renovate.json5` (JSON5 string-literal scan, never a copied regex), derives the scan set from `managerFilePatterns` with Renovate's own `/…/`-predicate semantics, and replays Renovate's `g`-flag `exec` loop. A throwaway-tree harness pins every rule. A new `validate-apps.yaml` job runs it; `renovate.json5` joins that workflow's `paths:` so a regex-only edit is gated too.

**Tech Stack:** Bash, Node 24 (`nodejs_24` in `shell.nix`; no new dependency), GitHub Actions (`cachix/install-nix-action@v31`, `nix-shell shell.nix`).

**Spec:** `docs/superpowers/specs/2026-12-02-renovate-marker-contract-design.md`

## Global Constraints

- **No file under `apps/` or `components/` changes** (spec § "Scope"). The 23 files with a `# serge:` line between marker and `version:` stay as they are.
- `renovate.json5` gets a comment only — `matchStrings`, `managerFilePatterns`, `packageRules` untouched.
- The regex and file patterns are **read from `renovate.json5` at run time, never copied** into the script or harness (spec Anti-goals). The harness's fixture `renovate.json5` is the one place the real values appear as literals, because the harness has no repo to read.
- Script shape per `CLAUDE.md`: `#!/usr/bin/env bash`, usage header, `set -euo pipefail`, `cd "$(dirname "$0")/.."`. Harness shape per the siblings: `mktemp -d`, `fail()`, `trap 'rm -rf "$TMP"' EXIT`, `expect_fail <label> <stderr pattern>`, `PASS`.
- Workflow rule per `CLAUDE.md`: the job is one `run:` line, no logic in YAML; no new dependency, no Docker image, no network beyond Nix.
- Failure output is a GitHub annotation per failure — `::error file=<path>::<message>` on stderr — and exit 1; success prints `OK` and one summary line `renovate markers: <n> files, <m> markers, all extracted` (spec §5.1).
- Exact failure messages (spec §5.1; the harness greps for the quoted fragments):
  - rule 1: `no usable regex custom manager found in renovate.json5`
  - rule 2: `renovate.json5 managerFilePatterns no longer covers <file>`
  - rule 3: `<file>: line <n>: '# renovate:' marker is not extracted by renovate.json5 matchStrings — only comment lines may sit between the marker and version:`; for the exotic-whitespace case the tail is `… — whitespace Renovate's regex engine does not recognize`
  - rule 4: `<file>: line <n>: marker-like comment Renovate will not see`
- Expected on today's tree: `OK` / `renovate markers: 37 files, 37 markers, all extracted` (spec §3.2, reproduced 2026-12-02).
- Public-repo privacy: no personal hostnames, IPs or domains anywhere.
- Never merge; never push to `master`.

## Review Focus

Spec-implied inputs no task's happy path exercises, most likely to bite first; each has its test added to the owning task below.

1. **A second `managerFilePatterns` in the config** (`kustomize:`, `flux:` managers in the real `renovate.json5` all carry one). A reasonable person expects the check to read *the regex manager's* list, not the first array named `managerFilePatterns` in the file. → Task 1 fixture config carries a decoy `kustomize.managerFilePatterns` **before** `customManagers`; if the script picked it, the floor rule would fail every `apps/*/metadata.yaml` and the clean-tree case would be red.
2. **Marker offset vs line start.** The match begins at `#`, the line begins at its indentation. Expect the script to compare the `#`'s offset, not column 0 — otherwise every indented marker is "not extracted". → Task 1 `adjacent` fixture is indented two spaces and must pass.
3. **A misspelled marker word** (`# renovetes: datasource=…`) — spec §5.2 expects it caught, but the spec's literal rule-4 regex (`renovate\s*:`) cannot see a typo *inside* the word. Expect any `# renov<anything>: datasource=`/`depName=` to be flagged. → Task 1 `near-miss` fixture, plus `near_miss_variants` on `renovate :`, `renovate:depName` and `Renovate:`.
4. **`//` comments *inside* the `matchStrings: [ … ]` brackets** containing quotes and brackets (the real file has them). Expect the string scan to skip them, not return `"not a pattern"`. → Task 1 fixture config has a decoy comment with quotes, brackets and a `# renovate:` marker inside the array; `serge_between_passes` and `clean_tree_passes` pin it: a scan that returned the decoy as a string would match nothing, and `adjacent` itself would go red.
5. **Pattern flags and forms Renovate accepts but this script does not.** Renovate: `/body/`, `/body/i`, `!…` negation, or a glob. Expect `/body/i` to work and everything else to fail *loudly* (rule 1), never to shrink the scan set silently. → Task 1 `pattern_flag_i_passes` and `pattern_glob_fails_loudly`.

---

### Task 1: `scripts/check-renovate-markers.sh` + `scripts/test-check-renovate-markers.sh`

Built test-first as one task: the script is the deliverable, the harness is its test, and a reviewer could not reject one while approving the other.

**Files:**
- Create: `scripts/check-renovate-markers.sh`
- Create: `scripts/test-check-renovate-markers.sh`
- Test: `scripts/test-check-renovate-markers.sh` (self-contained; run with `bash`, needs `node` on PATH)

**Interfaces:**
- Consumes: `renovate.json5` (read at run time); `node` on PATH.
- Produces: `bash scripts/check-renovate-markers.sh [<file>…]` → exit 0 with `OK` + summary on stdout, or exit 1 with `::error file=…::…` lines on stderr. With no arguments, scans every repo file matched by `managerFilePatterns`; with explicit paths, checks exactly those (used by the harness for single-file cases; rule 2's floor is skipped in that mode — the implementer's call per spec §5.1 "checked as given").
- Produces for Task 2: the `run:` line `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'`.

- [ ] **Step 1: Write the harness skeleton and the fixture tree** in `scripts/test-check-renovate-markers.sh`, mirroring `scripts/test-check-version-lockstep.sh` (header with the run line `nix-shell shell.nix --run 'bash scripts/test-check-renovate-markers.sh'` and "Needs node on PATH"; `REPO_ROOT`, `TMP`, `trap`, `fail()`). `new_tree()` creates `$TMP/tree` with `scripts/check-renovate-markers.sh` copied in, one `metadata.yaml` per fixture app below, `components/c/component.yaml`, and a `renovate.json5` **written as JSON5** — unquoted keys, a trailing comma inside each array, and the decoys Review Focus 1 and 4 describe:

  ```
  kustomize: { managerFilePatterns: ["/apps/.*/overlays/.*/kustomization\\.ya?ml/",], },   // decoy: appears BEFORE customManagers
  customManagers: [{ customType: "regex",
    managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",],
    matchStrings: [
      // decoy: "not a pattern" with [brackets] and "# renovate: datasource=x depName=y"
      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+)(?: registryUrl=(?<registryUrl>\\S+))?(?: extractVersion=(?<extractVersion>\\S+))?\\s+(?:#[^\n]*\s+)*version:\s*"?(?<currentValue>[^"\s]+)"?",
    ], },]
  ```

  (the `matchStrings[0]` literal is the real one from `renovate.json5`, with `\\S`/`\\s` as they appear in that file — double backslashes, because the harness heredoc is quoted and the script JSON-decodes them). Fixtures, each a minimal `spec:` block with the marker lines two-space indented like the real files (write the U+00A0 line with `node -e 'process.stdout.write("\u00a0")'`, never as a literal character in the heredoc):

  | app dir | content between marker and `version:` | expectation |
  |---|---|---|
  | `adjacent` | nothing | pass |
  | `between` | `# serge: notesRepo=sabre-io/Baikal` | pass (the #394 layout) |
  | `blank` | an empty line | pass |
  | `trailing` | nothing; `version: "6.7.9"   # tracks fireflyiii/core` | pass |
  | `key-between` | `displayName: "X"` | fail rule 3 |
  | `no-version` | `displayName: "X"`, then EOF | fail rule 3 |
  | `near-miss` | `# renovetes: datasource=docker depName=a/b` **instead of** a marker | fail rule 4 |
  | `stacked` | a second `# renovate: datasource=docker depName=a/two` line | fail rule 3 on the **second** line only |
  | `exotic-ws` | a line holding only U+00A0 | fail rule 3, `whitespace` |
  | `prose` | no marker; comments `# … no renovate annotation — move both` / `# … a datasource=helm one would …` | pass |
  | `two-markers` | marker + `version:`, then `other:` with marker + `displayName: "X"` + `version:` | fail rule 3 on the second marker only |
  | `unmarked` | `version: "1.0.0"` and nothing else | pass |
  | `components/c` | marker + `version: "v1.104.2"` | pass |

- [ ] **Step 2: Write the test functions and the runner list.** `run()` cds into `$T`, runs `bash scripts/check-renovate-markers.sh` (or `… "$T/<file>"` for explicit-file cases), captures `RC`/`$TMP/out`/`$TMP/err`. Reuse the sibling's `expect_fail <label> <stderr pattern>`. Write one function per case:

  - `clean_tree_passes` — fresh tree, then `rm -rf` the six failing fixtures (`key-between no-version near-miss stacked exotic-ws two-markers`); expect `RC=0`, `^OK$` in out, and out matching `renovate markers: 5 files, 5 markers, all extracted` (adjacent, between, blank, trailing, components/c — `unmarked` and `prose` carry no marker).
  - `key_between_fails` — `expect_fail key_between "apps/key-between/metadata.yaml: line 2: '# renovate:' marker is not extracted"`.
  - `no_version_fails` — `expect_fail no_version "apps/no-version/metadata.yaml: line 2: .*not extracted"`.
  - `serge_between_passes` — explicit file: `bash scripts/check-renovate-markers.sh apps/between/metadata.yaml` → `RC=0`.
  - `blank_line_between_passes` — explicit file on `apps/blank/metadata.yaml` → `RC=0`.
  - `trailing_comment_passes` — explicit file on `apps/trailing/metadata.yaml` → `RC=0`.
  - `near_miss_fails` — `expect_fail near_miss "apps/near-miss/metadata.yaml: line 2: marker-like comment Renovate will not see"`.
  - `near_miss_variants` — for each of `# renovate : datasource=docker depName=a/b`, `# renovate:depName=a/b`, `# Renovate: datasource=docker depName=a/b` written over `apps/near-miss`'s line 2: `expect_fail` on `marker-like`. (The last one matters: the real `matchStrings` has no `i` flag, so a capitalised marker is invisible to Renovate too — `markerAt` is case-sensitive on purpose.)
  - `stacked_fails_on_second_line_only` — run; `RC=1`; `grep -c 'not extracted' err` = 1; err matches `apps/stacked/metadata.yaml: line 3:` and does **not** match `line 2:`.
  - `exotic_whitespace_fails` — `expect_fail exotic_ws "apps/exotic-ws/metadata.yaml: line 2: .*whitespace Renovate's regex engine does not recognize"`.
  - `prose_passes` — explicit file on `apps/prose/metadata.yaml` → `RC=0`.
  - `two_markers_names_only_broken` — run; `RC=1`; exactly one `not extracted` line; it names `apps/two-markers/metadata.yaml: line 5:`.
  - `unmarked_passes` — explicit file on `apps/unmarked/metadata.yaml` → `RC=0`.
  - `component_passes` — explicit file on `components/c/component.yaml` → `RC=0`.
  - `config_regression_pre409_regex` — rewrite `$T/renovate.json5` with `node -e` (`readFileSync`/`replace`/`writeFileSync`, not `sed` — the backslashes fight it), replacing the JSON-string form `\\s+(?:#[^\\n]*\\s+)*version:` with `\\s+version:` — the fixture's decoy comment also quotes the group, so a bare replace on the group alone would edit the comment and leave the regex intact; expect `RC=1`; err names `apps/between` **and** `apps/blank` (both relied on the comment/whitespace tolerance); err does **not** name `apps/adjacent`.
  - `patterns_narrowed_fails` — rewrite `$T/renovate.json5` removing `, "/components/.*/component\\.yaml/"` (same `node -e` technique); `expect_fail patterns_narrowed "managerFilePatterns no longer covers components/c/component.yaml"`.
  - `config_without_regex_manager_fails` — `printf '{ extends: ["config:recommended"], }\n' > $T/renovate.json5`; `expect_fail no_manager "no usable regex custom manager found in renovate.json5"`.
  - `pattern_flag_i_passes` — change the apps pattern to `/apps/.*/metadata\\.yaml/i`; `RC=0` on a clean tree.
  - `pattern_glob_fails_loudly` — change the apps pattern to `apps/**/metadata.yaml` (no slashes); `expect_fail glob "no usable regex custom manager found in renovate.json5"`.

  Runner at the bottom, sibling-style: `for t in …; do "$t"; echo "ok $t"; done; echo PASS`.

- [ ] **Step 3: Run the harness, expect failure.**
  Run: `bash scripts/test-check-renovate-markers.sh`
  Expected: `FAIL:` immediately — `scripts/check-renovate-markers.sh: No such file or directory` (the copy in `new_tree` fails).

- [ ] **Step 4: Implement `scripts/check-renovate-markers.sh`.** Header per Global Constraints; `command -v node >/dev/null || { echo "::error::node is required (nix-shell shell.nix provides it)" >&2; exit 1; }`; then `node - "$@" <<'NODE' … NODE` with the program below. Quoted heredoc only — the `matchStrings` body must arrive byte-for-byte. Program (`process.argv.slice(2)` = explicit files, empty = scan mode):

  - **Config (rule 1).** `stripComments(src)` removes `//` and `/* */` outside string literals. Find every `customType\s*:\s*"regex"` in the stripped source; for each, walk back to its enclosing `{` and forward to its matching `}`; take that object's text. Require exactly one; collect `managerFilePatterns` and `matchStrings` via `arrayStrings(objText, key)`: find `key\s*:\s*\[`, then tokenise forward — `"…"` strings (honouring `\` escapes, decoded with `JSON.parse`, which also unescapes `\\S`), `//`/`/* */` comments skipped, nested `[`/`]` counted, stop at depth 0. Both arrays non-empty; else `fail("::error::renovate.json5: no usable regex custom manager found in renovate.json5")` (exit 1).
  - **Patterns → predicates.** ) minus the `!`. Anything else (`!`, glob) → rule-1 failure naming the pattern. Compile with `new RegExp(body, flags)`. This is Renovate's `getRegexPredicate` (`lib/util/string-match.ts`): `regEx(body, 'i'?).test(path)`, unanchored.
  - **Scan set.** `walk('.')` every file (skip `.git`), repo-relative, `/`-separated. Scan set = files where **some** pattern's `.test(path)` is true. In explicit-file mode the scan set is the arguments and rule 1 still runs (a broken config must never pass); the walk — and with it rule 2's floor, which is a property of the tree — is skipped.
  - **Floor (rule 2, scan mode only).** Every walked file matching `^apps/[^/]+/metadata\.yaml$` or `^components/[^/]+/component\.yaml$` must be in the scan set; else `::error::renovate.json5 managerFilePatterns no longer covers <file>` per missing file.
  - **Per file (rules 3–4).** Read UTF-8. `markerAt(line)`: `/^[ \t]*#[ \t]*renovate:[ \t]*datasource=/` — a comment starting with `renovate: datasource=`; record `{ off: lineStart + line.indexOf('#'), line: n }` (**the `#`'s offset, not the line's** — the match starts at `#`). Run every `matchString` as `new RegExp(s, 'g')` and collect `{ index, end: index + m[0].length, text: m[0] }` from `matchAll`. For each marker, `extracted` iff some match has `index <= marker.off < end` **and** the marker is the first marker in that span (no other marker with `index <= other.off < end` and `other.off < marker.off`) **and** `!NON_RE2_WS.test(match.text)`, where `NON_RE2_WS = /[\u000b\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]/` (write it with `\u` escapes only, never literal characters — literal Unicode in a heredoc was mangled in prototyping). Unextracted → `::error file=<f>::<f>: line <n>: '# renovate:' marker is not extracted by renovate.json5 matchStrings — only comment lines may sit between the marker and version:`; if the only spanning match failed on the whitespace test, the tail is `… — whitespace Renovate's regex engine does not recognize` instead.
  - **Rule 4.** `NEAR = /^[ \t]*#[ \t]*renov\w*[ \t]*:[ \t]*(datasource|depName)[ \t]*=/i` — comment starts with `renov<word>: datasource=`/`depName=` (this is **wider than the spec's literal regex**; it is what makes `renovetes` catchable — Review Focus 3). A line matching `NEAR` but not `markerAt` → `::error file=<f>::<f>: line <n>: marker-like comment Renovate will not see`. A real marker line matches both and is exempt.
  - **Output.** Count marker files and markers across the scan set; on zero failures print `OK` and `renovate markers: <files> files, <markers> markers, all extracted`; exit 0. Otherwise exit 1 (errors already on stderr).

- [ ] **Step 5: Run the harness, expect all cases `ok` then `PASS`.**
  Run: `bash scripts/test-check-renovate-markers.sh`
  Expected: one `ok <name>` line per function, then `PASS`.

- [ ] **Step 6: Run the check on the real tree.**
  Run: `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` (or plain `bash …` where `node` is on PATH)
  Expected: `OK` and `renovate markers: 37 files, 37 markers, all extracted`.

- [ ] **Step 7: Prove the regex guard on the real files, by hand, not committed.** The script reads `renovate.json5` from the repo root, so swap the file in place and restore it: `cp -f renovate.json5 /tmp/rj.bak && node -e 'const fs=require("fs");fs.writeFileSync("renovate.json5",fs.readFileSync("renovate.json5","utf8").replace("\\\\s+(?:#[^\\\\n]*\\\\s+)*version:","\\\\s+version:"))' && bash scripts/check-renovate-markers.sh; cp -f /tmp/rj.bak renovate.json5` — the spec's §7 item. Anchor on `\\s+(?:#[^\\n]*\\s+)*version:` (the JSON-string form, double backslashes), never on the bare group: the comment block above the regex quotes the same group in single-backslash form, and a bare `replace` edits that comment instead and the check stays green. Verified 2026-12-02 with this exact one-liner: 23 `not extracted` errors — baikal, casdoor, cert-manager, external-secrets, flux-operator-mcp, frpc, gogs, headscale, jellyfin, litellm, nfs-provisioner, oauth2-proxy, open-webui, reflector, remnawave, rustdesk-server-oss, step-certificates, step-issuer, tailscale, traefik, vaultwarden, wg-easy, whoami — the issue's list, verbatim. After the restore, `git status --short renovate.json5` prints nothing.

- [ ] **Step 8: Commit**
  ```bash
  git add scripts/check-renovate-markers.sh scripts/test-check-renovate-markers.sh
  git commit -m "ci(renovate): check every '# renovate:' marker is extracted by renovate.json5 (#394)"
  ```

---

### Task 2: `validate-apps.yaml` job and trigger paths

**Files:**
- Modify: `.github/workflows/validate-apps.yaml` — `paths:` of both `pull_request` and `push` (after `'scripts/**'`); new job `renovate-markers` after `version-lockstep`, before `e2e`.

**Interfaces:**
- Consumes: Task 1's `bash scripts/check-renovate-markers.sh`.
- Produces: CI job `renovate-markers` (repo-level, no `if:`), triggered on PR / push to master / weekly schedule, and on `renovate.json5`-only edits.

- [ ] **Step 1: Add `'renovate.json5'` to both `paths:` lists**, immediately after `- 'scripts/**'`, in `pull_request` and `push` alike (spec §5.3 bullet 2).

- [ ] **Step 2: Add the job** with a comment block in the house style of the two sibling jobs:

  ```yaml
    # Every "# renovate:" marker must be extracted by the regex custom manager in
    # renovate.json5. A marker Renovate cannot see (#394: a "# serge:" line between
    # the marker and version:, fixed by #409) silently degrades the bump to
    # image-only — the catalog keeps advertising the old spec.version. The check
    # reads the live regex and file patterns, so it also goes red on a regex edit
    # that stops matching, or a pattern edit that drops a metadata/component file.
    renovate-markers:
      runs-on: ubuntu-latest
      steps:
        - uses: actions/checkout@v6
        - uses: cachix/install-nix-action@v31
          with:
            nix_path: nixpkgs=channel:nixos-26.05
        - name: Check Renovate markers are extracted
          run: nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'
  ```

- [ ] **Step 3: Validate the YAML parses and the job is where it should be.** Run: `nix-shell shell.nix --run 'yq ".jobs | keys | .[]" .github/workflows/validate-apps.yaml'` (`yq-go` is in `shell.nix`) → the keys list `catalog-categories no-remote-bases detect-changes validate app-components version-lockstep renovate-markers e2e` in that order. Run: `nix-shell shell.nix --run 'REN=renovate.json5 yq "[.on.pull_request.paths, .on.push.paths] | map(contains([strenv(REN)]))" .github/workflows/validate-apps.yaml'` → `- true` twice. (Both forms were checked against yq v4.54: the expression carries no quotes, so it survives the `--run '…'` wrapper; `index("…")` does not.) A YAML file GitHub cannot parse shows up as a zero-job run on push (`CLAUDE.md`), so the PR's check list is the second proof.

- [ ] **Step 4: Commit**
  ```bash
  git add .github/workflows/validate-apps.yaml
  git commit -m "ci(validate-apps): run the renovate marker check on PRs, pushes and the weekly sweep (#394)"
  ```

---

### Task 3: Skill and README wording

**Files:**
- Modify: `.claude/skills/librepod-app/SKILL.md` — `metadata.yaml` example `version:` block (~line 529–533); "Shared components" (~line 1098); Conventions, new `### Renovate marker` entry after "Image tag — overlay only" (~line 1162). The "Image versions" paragraph (~line 499) is referenced, not modified.
- Modify: `components/README.md:19` — one clause on the "Version = native version" bullet.

**Interfaces:**
- Consumes: nothing from Tasks 1–2 at build time; references the script path and the CI job by name.
- Produces: documented contract for app authors (spec §5.4).

**Docs are verified by reading, not by a test** — the repo has no prose linter; the step records what to look for. Per `CLAUDE.md`'s script/test rule, no test file.

- [ ] **Step 1: Rewrite the example's `version:` comment block** (the four lines after `version: "<upstream app version>"`) so it says *when* the marker is right instead of "keep any renovate annotation OFF it" for every app:

  ```yaml
    # renovate: datasource=docker depName=<org>/<image>   # Kustomize type, or lockstep Helm — see "Image versions"
    version: "<upstream app version>"   # e.g. "2.353.0" — ALWAYS the application version actually deployed, never the Helm chart version.
                                        # Kustomize type: the overlay's images[].newTag. Helm type: the pinned chart's baked
                                        # image tag / appVersion — derived, not independent (see "Image versions" above).
  ```

  Keep the last two comment lines as they are; drop only the clause `and keep any renovate annotation OFF it (a docker-datasource annotation would drift it past the chart)` and point at "Image versions" for the rule. Then add, directly under the closing ``` of that example (before `> **Self-built apps…**`), the contract note:

  > **Renovate marker contract.** `# renovate: datasource=<docker|github-releases|helm|…> depName=<name>[ registryUrl=<url>][ extractVersion=<regex>]` — field order is fixed; the captured value is the `version:` line (one token, quotes optional, a trailing comment is fine). Own line, **directly above `version:`**. Other hints go **above the marker**: `# serge: notesRepo=…` is grepped anywhere in the file by the AI reviewer, so its position is free — put it before. The regex tolerates full comment lines between the marker and `version:` (since #409), so an existing `# serge:` line there is **valid — leave it where it is** (moving it re-publishes the app artifact for nothing). A non-comment line between the two breaks the match and Renovate silently stops tracking the dep — `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` fails on that, and `validate-apps.yaml` runs it on every PR.

- [ ] **Step 2: Add the Conventions entry** after `### Image tag — overlay only (Kustomize type)`, in the skill's ❌/✅ form — one heading, one prose paragraph, one ```yaml block holding the WRONG/CORRECT pair, the same shape as the ConfigMap convention above it:

  **Heading:** `### Renovate marker — last comment before ` + backticked `version:` + `, never a second one` (i.e. the heading text is: Renovate marker — last comment before `version:`, never a second one).

  **Prose (one paragraph, verbatim):** The marker is `# renovate: datasource=… depName=…` on its own line. The regex custom manager in `renovate.json5` tolerates *full comment lines* between it and `version:` and nothing else, and Renovate reads a non-match as "nothing to do" — no error, the bump silently becomes image-only and the catalog keeps the old version (#394, fixed by #409). So: put other hints (`# serge: notesRepo=…`, which the AI reviewer greps anywhere in the file) **above** the marker; never a key between the two; never two markers over one `version:`. The layout 23 apps carry today — marker, `# serge:` line, `version:` — **is valid; leave it where it is** (reordering re-publishes 23 artifacts for a comment). Whether an app gets a marker at all is decided under "Image versions". `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` fails on any marker Renovate cannot see; `validate-apps.yaml` runs it on every PR.

  **Block:**

  ```yaml
  # ❌ WRONG — a key between marker and version: Renovate sees no dependency here
    # renovate: datasource=docker depName=org/image
    displayName: "X"
    version: "1.0.0"

  # ✅ CORRECT — other hints above the marker; only comment lines (or nothing) between
    # serge: notesRepo=org/image
    # renovate: datasource=docker depName=org/image
    version: "1.0.0"
  ```

- [ ] **Step 3: One sentence in "Shared components"** (after `Authoring rules and the descriptor format: \`components/README.md\`.`):

  > The same `# renovate:` marker rules apply to `spec.version` in `components/<name>/component.yaml` (Renovate's regex manager covers it; `scripts/check-renovate-markers.sh` checks it).

- [ ] **Step 3b: One clause in `components/README.md:19`.** Extend the "Version = native version" bullet's parenthetical: `(Renovate bumps both; the \`# renovate:\` marker sits directly above \`spec.version\`, other hints above it — see the librepod-app skill's "Renovate marker" convention)`.

- [ ] **Step 3c: Add the `renovate.json5` comment line** (spec §5.5, builder's call — worth it: it is the one place a regex editor looks). In the `matchStrings` comment block, after the line `(silently: renovate reads a non-match as "nothing to do").`, add: `// \`scripts/check-renovate-markers.sh\` runs this regex over every marker file in CI (\`validate-apps.yaml\`).`

- [ ] **Step 3d: Verify by reading.** `grep -n 'check-renovate-markers' .claude/skills/librepod-app/SKILL.md components/README.md renovate.json5` → 2 hits in the skill (contract note + Conventions), 1 in README, 1 in `renovate.json5`; `grep -c 'keep any renovate annotation OFF it' .claude/skills/librepod-app/SKILL.md` → `0`.

- [ ] **Step 4: Commit**
  ```bash
  git add .claude/skills/librepod-app/SKILL.md components/README.md renovate.json5
  git commit -m "docs(skill): document the '# renovate:' marker contract and make the example conditional (#394)"
  ```

---

## Verification (whole branch)

- `bash scripts/test-check-renovate-markers.sh` → `PASS`.
- `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` → `OK`, `37 files, 37 markers, all extracted`.
- `renovate-markers` job present and green on the PR; present in the `push` run after merge.
- No `apps/` or `components/` file in `git diff --stat master…HEAD`.

## Decisions made here (unattended; all overridable)

| Decision | Choice | Why |
|---|---|---|
| Near-miss regex | `#[ \t]*renov\w*[ \t]*:[ \t]*(datasource\|depName)[ \t]*=` — wider than spec §5.1 rule 4's literal | the spec's own `renovetes` fixture is invisible to the spec's regex (verified); this one catches it and stays quiet on all 52 real files, including openbao's "a datasource=helm one would" prose |
| Rule-4 anchor | comment **starts** with `renov…:` | a mid-line mention would flag prose; firecrawl's trailing `newTag: … # renovate:` markers live in overlays, which this manager doesn't scan |
| Config lookup scope | the `customType: "regex"` object inside `customManagers`, found by brace-walking the comment-stripped source | the real file has three `managerFilePatterns` arrays; a bare name lookup picks `kustomize:`'s and fails all 52 floor files (verified in prototyping) |
| Marker offset | the `#`'s offset, not the line start | the match begins at `#`; column-0 comparison marked all 37 real markers unextracted (verified) |
| Pattern forms accepted | `/body/` and `/body/i` only; `!…` and globs fail rule 1 | exactly Renovate's `getRegexPredicate` (`string-match.ts`); fail loudly rather than guess |
| Exotic-whitespace class | `\u` escapes only | literal Unicode in a heredoc was mangled during prototyping (a pasted U+2028 split the regex literal — four times) |
| Pre-#409 regression case | asserts `blank` fails too | the deleted group `(?:#[^\n]*\s+)*` is also what let a blank line sit between; `between` alone under-specifies the mechanism |
| Harness config rewrites | `node -e` with `replace`, anchored on the `…version:` tail, not `sed` | the `\\s`/`\\n` backslash nesting defeated `sed`; and the config's own comment quotes the group, so a bare first-occurrence replace edits the comment (verified: zero failures, silently green) |
| Explicit-file mode | rules 1–2's config checks run, the floor check does not | a broken config must never pass; the floor is a property of the tree, not of one file |
| Docs verification | by reading + grep | no prose linter in the repo; a test would test nothing |
| Plan structure | 3 tasks; script+harness as one | a reviewer could not reject the harness while approving the script it tests |
