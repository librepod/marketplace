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
- Failure output is a GitHub annotation per failure — `::error file=<path>[,line=<n>]::<message>` on stderr — and exit 1; success prints `OK` and one summary line `renovate markers: <scanned> files scanned, <m> markers in <k> files, all extracted` (spec §5.1 — scanned files and marker files are both named, so a CI reader does not mistake 37 markers for 37 files scanned).
- Exact failure messages (spec §5.1; the harness greps for the quoted fragments):
  - rule 1, one message per cause so a red run explains itself (`::error file=renovate.json5::renovate.json5: …`):
    - no regex manager: `no customType: "regex" manager — nothing for this check to read`
    - more than one: `has <n> customType: "regex" managers; this check reads exactly one`
    - an empty array: `regex custom manager has an empty managerFilePatterns` / `… an empty matchStrings`
    - a pattern that is not `/regex/` or `/regex/i`: `managerFilePatterns: "<pattern>" is not a /regex/ pattern (expected /…/ or /…/i) — this check cannot evaluate it`
    - `matchStringsStrategy` other than `any`: `matchStringsStrategy: "<v>" — this check models only "any" (one match → one dependency); remove it or teach the check`
    - a string literal that does not decode (a JSON5-only escape): `cannot decode a string literal near …` — as an annotation, never a stack trace
    - a `matchStrings` entry that does not compile: `matchStrings entry does not compile: …`
  - rule 2: `renovate.json5 managerFilePatterns no longer covers <file>`
  - rule 3: `<file>: line <n>: '# renovate:' marker is not extracted by renovate.json5 matchStrings — <cause>`, the cause being `only comment lines may sit between the marker and version:` (a non-comment line, or nothing, follows), `a second '# renovate:' marker above the same version: is swallowed as a comment line`, `whitespace Renovate's regex engine does not recognize`, or `comment lines do reach version: after it, so the marker's own syntax is at fault`
  - rule 4: `<file>: line <n>: marker-like comment Renovate will not see`
- Expected on today's tree: `OK` / `renovate markers: 52 files scanned, 37 markers in 37 files, all extracted` (spec §3.2, reproduced 2026-12-02).
- Public-repo privacy: no personal hostnames, IPs or domains anywhere.
- Never merge; never push to `master`.

## Review Focus

Spec-implied inputs no task's happy path exercises, most likely to bite first; each has its test added to the owning task below.

1. **A second `managerFilePatterns` in the config** (`kustomize:`, `flux:` managers in the real `renovate.json5` all carry one). A reasonable person expects the check to read *the regex manager's* list, not the first array named `managerFilePatterns` in the file. → Task 1 fixture config carries a decoy `kustomize.managerFilePatterns` **before** `customManagers`; if the script picked it, the floor rule would fail every `apps/*/metadata.yaml` and the clean-tree case would be red.
2. **Marker offset vs line start.** The match begins at `#`, the line begins at its indentation. Expect the script to compare the `#`'s offset, not column 0 — otherwise every indented marker is "not extracted". → Task 1 `adjacent` fixture is indented two spaces and must pass.
3. **A misspelled marker word** (`# renovetes: datasource=…`) — spec §5.2 expects it caught, but the spec's literal rule-4 regex (`renovate\s*:`) cannot see a typo *inside* the word. Expect any `# renov<anything>: datasource=`/`depName=` to be flagged. → Task 1 `near-miss` fixture, plus `near_miss_variants` on `renovate :`, `renovate:depName` and `Renovate:`.
4. **`//` comments *inside* the `matchStrings: [ … ]` brackets** containing quotes and brackets (the real file has them). Expect the string scan to skip them, not return `"not a pattern"`. → Task 1 fixture config has a decoy comment with quotes, brackets and a `# renovate:` marker inside the array; `serge_between_passes` and `clean_tree_passes` pin it: a scan that returned the decoy as a string would match nothing, and `adjacent` itself would go red.
5. **Pattern flags and forms Renovate accepts but this script does not.** Renovate: `/body/`, `/body/i`, `!…` negation, or a glob. Expect `/body/i` to work and everything else to fail *loudly* (rule 1), never to shrink the scan set silently. → Task 1 `pattern_flag_i_passes` and `pattern_glob_fails_loudly`.
6. **A marker *after* `version:`** — `version: "1.0.0"   # renovate: datasource=docker depName=a/b`, the overlay style (`newTag: … # renovate: …`) an author copies into `metadata.yaml`. Renovate needs the marker before `version:`, so it is a non-match, and a rule 4 anchored to the start of the comment would pass it silently — the #394 failure class, invisible to the check. → Task 1 `trailing-marker` fixture; rule 4 is unanchored (Review round 1, finding 4).
7. **An explicit path given from a subdirectory.** The script `cd`s to the repo root before Node sees `"$@"`, so a relative path would be read against the root, not the caller's directory. → Task 1 `explicit_path_from_subdir`; arguments are resolved against the invocation directory before the `cd`.

---

### Task 1: `scripts/check-renovate-markers.sh` + `scripts/test-check-renovate-markers.sh`

Built test-first as one task: the script is the deliverable, the harness is its test, and a reviewer could not reject one while approving the other.

**Files:**
- Create: `scripts/check-renovate-markers.sh`
- Create: `scripts/test-check-renovate-markers.sh`
- Test: `scripts/test-check-renovate-markers.sh` (self-contained; run with `bash`, needs `node` on PATH)

**Interfaces:**
- Consumes: `renovate.json5` (read at run time); `node` on PATH.
- Produces: `bash scripts/check-renovate-markers.sh [<file>…]` → exit 0 with `OK` + summary on stdout, or exit 1 with `::error file=…::…` lines on stderr. With no arguments, scans every repo file matched by `managerFilePatterns`; with explicit paths, checks exactly those (used by the harness for single-file cases; rule 2's floor is skipped in that mode — the implementer's call per spec §5.1 "checked as given"). Explicit paths are relative to the **caller's** working directory: the wrapper records `$PWD` before its `cd` to the repo root and Node resolves each argument against it; annotations and messages name the file relative to the repo root (as given, when it lives outside the repo).
- Produces for Task 2: the `run:` line `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'`.

- [x] **Step 1: Write the harness skeleton and the fixture tree** in `scripts/test-check-renovate-markers.sh`, mirroring `scripts/test-check-version-lockstep.sh` (header with the run line `nix-shell shell.nix --run 'bash scripts/test-check-renovate-markers.sh'` and "Needs node on PATH"; `REPO_ROOT`, `TMP`, `trap`, `fail()`). `new_tree()` creates `$TMP/tree` with `scripts/check-renovate-markers.sh` copied in, one `metadata.yaml` per fixture app below, `components/c/component.yaml`, and a `renovate.json5` **written as JSON5** — unquoted keys, a trailing comma inside each array, and the decoys Review Focus 1 and 4 describe:

  ```
  kustomize: { managerFilePatterns: ["/apps/.*/overlays/.*/kustomization\\.ya?ml/",], },   // decoy: appears BEFORE customManagers
  customManagers: [{ customType: "regex",
    managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",],
    matchStrings: [
      // decoy: "not a pattern" with [brackets] and "# renovate: datasource=x depName=y"
      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+)(?: registryUrl=(?<registryUrl>\\S+))?(?: extractVersion=(?<extractVersion>\\S+))?\\s+(?:#[^\n]*\s+)*version:\s*"?(?<currentValue>[^"\s]+)"?",
    ], },]
  ```

  (the `matchStrings[0]` literal is copied **verbatim** from `renovate.json5` — double backslashes throughout, including the comment-tolerance group `(?:#[^\\n]*\\s+)*`, because the harness heredoc is quoted and the script JSON-decodes them; the block above shows that group with single backslashes, which is not what the file has — copy from the file, not from this block). Fixtures, each a minimal `spec:` block with the marker lines two-space indented like the real files (write the U+00A0 line with `node -e 'process.stdout.write("\u00a0")'`, never as a literal character in the heredoc):

  | app dir | content between marker and `version:` | expectation |
  |---|---|---|
  | `adjacent` | nothing | pass |
  | `between` | `# serge: notesRepo=sabre-io/Baikal` | pass (the #394 layout) |
  | `blank` | an empty line | pass |
  | `trailing` | nothing; `version: "6.7.9"   # tracks fireflyiii/core` | pass |
  | `key-between` | `displayName: "X"` | fail rule 3 |
  | `no-version` | `displayName: "X"`, then EOF | fail rule 3 |
  | `near-miss` | `# renovetes: datasource=docker depName=a/b` **instead of** a marker | fail rule 4 |
| `trailing-marker` | no marker above; `version: "1.0.0"   # renovate: datasource=docker depName=a/b` — the overlay `newTag: … # renovate:` style copied into `metadata.yaml` | fail rule 4, `marker-like` (Review Focus 6) |
  | `stacked` | a second `# renovate: datasource=docker depName=a/two` line | fail rule 3 on the **second** line only |
  | `exotic-ws` | a line holding only U+00A0 | fail rule 3, `whitespace` |
  | `prose` | no marker; comments `# … no renovate annotation — move both` / `# … a datasource=helm one would …` | pass |
  | `two-markers` | marker + `version:`, then `other:` with marker + `displayName: "X"` + `version:` | fail rule 3 on the second marker only |
  | `unmarked` | `version: "1.0.0"` and nothing else | pass |
  | `two-good` | marker + `version:`, `other:`, marker + `version:` — two valid markers in one file | pass, `2 markers in 1 files` |
  | `malformed` | `# renovate: datasource=docker` (no `depName`) + `version:` | fail rule 3, tail names `the marker's own syntax` |
  | `components/c` | marker + `version: "v1.104.2"` | pass |

- [x] **Step 2: Write the test functions and the runner list.** `run()` cds into `$T`, runs `bash scripts/check-renovate-markers.sh` (or `… "$T/<file>"` for explicit-file cases), captures `RC`/`$TMP/out`/`$TMP/err`. Reuse the sibling's `expect_fail <label> <stderr pattern>`. Write one function per case:

  - `clean_tree_passes` — fresh tree, then `rm -rf` the seven failing fixtures (`key-between no-version near-miss trailing-marker stacked exotic-ws two-markers`); expect `RC=0`, `^OK$` in out, and out matching `renovate markers: 7 files scanned, 5 markers in 5 files, all extracted` (seven files remain — adjacent, between, blank, trailing, prose, unmarked, components/c — of which adjacent, between, blank, trailing and components/c carry the five markers).
  - `key_between_fails` — `expect_fail key_between "apps/key-between/metadata.yaml: line 2: '# renovate:' marker is not extracted"`.
  - `no_version_fails` — `expect_fail no_version "apps/no-version/metadata.yaml: line 2: .*not extracted"`.
  - `serge_between_passes` — explicit file: `bash scripts/check-renovate-markers.sh apps/between/metadata.yaml` → `RC=0`.
  - `blank_line_between_passes` — explicit file on `apps/blank/metadata.yaml` → `RC=0`.
  - `trailing_comment_passes` — explicit file on `apps/trailing/metadata.yaml` → `RC=0`.
  - `near_miss_fails` — `expect_fail near_miss "apps/near-miss/metadata.yaml: line 2: marker-like comment Renovate will not see"`.
  - `near_miss_variants` — for each of `# renovate : datasource=docker depName=a/b`, `# renovate:depName=a/b`, `# Renovate: datasource=docker depName=a/b` written over `apps/near-miss`'s line 2: `expect_fail` on `marker-like`. (The last one matters: the real `matchStrings` has no `i` flag, so a capitalised marker is invisible to Renovate too — `markerAt` is case-sensitive on purpose.)
  - `trailing_marker_fails` — `expect_fail trailing_marker "apps/trailing-marker/metadata.yaml: line 2: marker-like comment Renovate will not see"` (Review Focus 6: a line-anchored rule 4 passes this file silently).
  - `explicit_path_from_subdir` — `( cd "$T/scripts" && bash check-renovate-markers.sh ../apps/between/metadata.yaml )` → `RC=0`; then the same from `$T/scripts` on `../apps/key-between/metadata.yaml` → `RC=1` and err names `apps/key-between/metadata.yaml: line 2:` (repo-relative, not `../apps/…`).
  - `stacked_fails_on_second_line_only` — run; `RC=1`; `grep -c 'not extracted' err` = 1; err matches `apps/stacked/metadata.yaml: line 3:` and does **not** match `line 2:`.
  - `exotic_whitespace_fails` — `expect_fail exotic_ws "apps/exotic-ws/metadata.yaml: line 2: .*whitespace Renovate's regex engine does not recognize"`.
  - `prose_passes` — explicit file on `apps/prose/metadata.yaml` → `RC=0`.
  - `two_markers_names_only_broken` — run; `RC=1`; exactly one `not extracted` line; it names `apps/two-markers/metadata.yaml: line 5:`.
  - `unmarked_passes` — explicit file on `apps/unmarked/metadata.yaml` → `RC=0`.
  - `component_passes` — explicit file on `components/c/component.yaml` → `RC=0`.
  - `config_regression_pre409_regex` — rewrite `$T/renovate.json5` with `node -e` (`readFileSync`/`replace`/`writeFileSync`, not `sed` — the backslashes fight it), replacing the JSON-string form `\\s+(?:#[^\\n]*\\s+)*version:` with `\\s+version:` — the fixture's decoy comment also quotes the group, so a bare replace on the group alone would edit the comment and leave the regex intact; expect `RC=1`; err names `apps/between` and does **not** name `apps/adjacent` **or** `apps/blank`. Only the comment-line tolerance is gone: the remaining `\\s+` still matches the blank line's `\\n\\n  `, so `blank` keeps passing under the pre-#409 regex too (Review round 1, finding 3 — the earlier "and `apps/blank`" assertion was false).
  - `patterns_narrowed_fails` — rewrite `$T/renovate.json5` removing `, "/components/.*/component\\.yaml/"` (same `node -e` technique); `expect_fail patterns_narrowed "managerFilePatterns no longer covers components/c/component.yaml"`.
  - `config_without_regex_manager_fails` — `printf '{ extends: ["config:recommended"], }\n' > $T/renovate.json5`; `expect_fail no_manager 'no customType: "regex" manager'`.
  - `config_with_two_regex_managers_fails` — append a second `customType: "regex"` object to the fixture's `customManagers` (same `node -e` technique); `expect_fail two_managers 'has 2 customType: "regex" managers; this check reads exactly one'`.
  - `config_with_empty_matchstrings_fails` — rewrite `matchStrings: [ … ]` to `matchStrings: [],` (same technique); `expect_fail empty_matchstrings 'regex custom manager has an empty matchStrings'`.
  - `pattern_flag_i_passes` — change the apps pattern to the uppercase `/APPS\\/.*\\/METADATA\\.yaml/i` on a clean tree; `RC=0` and the full summary (the flag must be honoured, not merely accepted — with it dropped the floor fails).
  - `pattern_glob_fails_loudly` — change the apps pattern to `apps/**/metadata.yaml` (no slashes); `expect_fail glob 'is not a /regex/ pattern'`.
  - `pattern_negated_fails_loudly` — change the apps pattern to `!/apps/.*/metadata\\.yaml/`; `expect_fail negated 'managerFilePatterns: "!/apps/'`.
  - `config_with_empty_patterns_fails` — rewrite `managerFilePatterns` to `[]`; `expect_fail empty_patterns 'empty managerFilePatterns'`.
  - `config_with_quoted_keys_passes` — rewrite the fixture config with quoted keys; clean tree; `RC=0` + full summary.
  - `config_with_bad_escape_fails_with_annotation` — `\\q` inside the real matchString; `expect_fail bad_escape 'renovate.json5: cannot decode'`; the first stderr line is a `::error file=renovate.json5::` annotation and no `node:internal` frame leaks.
  - `config_with_strategy_fails_loudly` — add `matchStringsStrategy: "combination"`; `expect_fail strategy 'matchStringsStrategy: "combination".*this check models only "any"'`.
  - `two_valid_markers_pass` — explicit file on `apps/two-good/metadata.yaml`; `RC=0`, summary `1 files scanned, 2 markers in 1 files`.
  - `second_matchstring_extracts` — insert a `registryUrl=`-mandatory matchString before the real one; explicit file on `apps/adjacent/metadata.yaml` → `RC=0` (spec §8: all matchStrings run, unioned).
  - `malformed_marker_names_its_own_syntax` — explicit file on `apps/malformed/metadata.yaml`; `RC=1`; tail names `marker's own syntax`, not `only comment lines`.
  - `key_between_fails` also pins the annotation shape: first stderr line starts `::error file=apps/key-between/metadata.yaml,line=2::`.

  Runner at the bottom, sibling-style: `for t in …; do "$t"; echo "ok $t"; done; echo PASS`.

- [x] **Step 3: Run the harness, expect failure.**
  Run: `bash scripts/test-check-renovate-markers.sh`
  Expected: non-zero exit before any `ok` line. With `set -euo pipefail` the failing `cp` in `new_tree` ends the run with cp's own message — `cp: cannot stat '<repo>/scripts/check-renovate-markers.sh': No such file or directory` — not a `FAIL:` line; that is the harness working, not a harness bug (Review round 1, finding 13). Observed 2026-12-02, verbatim.

- [x] **Step 4: Implement `scripts/check-renovate-markers.sh`.** Header per Global Constraints; `command -v node >/dev/null || { echo "::error::node is required (nix-shell shell.nix provides it)" >&2; exit 1; }`; record `INVOKE_DIR="$PWD"` before the `cd`; then `node - "$@" <<'NODE' … NODE` with the program below. Quoted heredoc only — the `matchStrings` body must arrive byte-for-byte. Program (`process.argv.slice(2)` = explicit files, empty = scan mode):

  - **Config (rule 1).** `stripComments(src)` removes `//` and `/* */` outside string literals. Find every `customType\s*:\s*"regex"` in the stripped source; for each, walk back to its enclosing `{` and forward to its matching `}`; take that object's text. Zero → `renovate.json5: no customType: "regex" manager — nothing for this check to read`; more than one → `renovate.json5: has <n> customType: "regex" managers; this check reads exactly one`. Collect `managerFilePatterns` and `matchStrings` via `arrayStrings(objText, key)`: find `key\s*:\s*\[`, then tokenise forward — `"…"` strings (honouring `\` escapes, decoded with `JSON.parse`, which also unescapes `\\S`), `//`/`/* */` comments skipped, nested `[`/`]` counted, stop at depth 0. Keys may be bare or quoted (`["']?key["']?`). An empty array → `renovate.json5: regex custom manager has an empty <key>`. A `matchStringsStrategy` other than `any` → `renovate.json5: matchStringsStrategy: "<v>" — this check models only "any" (one match → one dependency); remove it or teach the check`. A string literal `JSON.parse` rejects → `renovate.json5: cannot decode a string literal near …` (wrapped in try/catch — never a stack trace). Every rule-1 failure prints as `::error file=renovate.json5::renovate.json5: …` and exits 1 — one message per cause (Review round 1, finding 10).
  - **Patterns → predicates.** Each pattern must match `/^\/(.*)\/(i?)$/`: a leading `/`, a greedy body (so a body containing `/` survives, e.g. `/apps\/.*\/metadata\.yaml/`), and a closing `/` optionally followed by `i` — Renovate's `isRegexMatch` (`^!?\/` … `\/i?`) minus the `!`. Anything else (`!`, glob) → `renovate.json5: managerFilePatterns: "<pattern>" is not a /regex/ pattern (expected /…/ or /…/i) — this check cannot evaluate it`. Compile with `new RegExp(body, flags)`. This is Renovate's `getRegexPredicate` (`lib/util/string-match.ts`): `regEx(body, 'i'?).test(path)`, unanchored.
  - **Scan set.** `walk('.')` every file (skip `.git`), repo-relative, `/`-separated. Scan set = files where **some** pattern's `.test(path)` is true. In explicit-file mode the scan set is the arguments and rule 1 still runs (a broken config must never pass); the walk — and with it rule 2's floor, which is a property of the tree — is skipped. Each argument is resolved with `path.resolve(process.env.INVOKE_DIR, arg)` — the caller's directory, captured before the `cd` (Review round 1, finding 12) — and named `path.relative(repoRoot, abs)` in annotations and messages, or as given when it lives outside the repo.
  - **Floor (rule 2, scan mode only).** Every walked file matching `^apps/[^/]+/metadata\.yaml$` or `^components/[^/]+/component\.yaml$` must be in the scan set; else `::error::renovate.json5 managerFilePatterns no longer covers <file>` per missing file.
  - **Per file (rules 3–4).** Read UTF-8. `markerAt(line)`: `/^[ \t]*#[ \t]*renovate:[ \t]*datasource=/` — a comment starting with `renovate: datasource=`; record `{ off: lineStart + line.indexOf('#'), line: n }` (**the `#`'s offset, not the line's** — the match starts at `#`). Run every `matchString` as `new RegExp(s, 'g')` and collect `{ index, end: index + m[0].length, text: m[0] }` from `matchAll`. For each marker, `extracted` iff some match has `index <= marker.off < end` **and** the marker is the first marker in that span (no other marker with `index <= other.off < end` and `other.off < marker.off`) **and** `!NON_RE2_WS.test(match.text)`, where `NON_RE2_WS = new RegExp("[\\u000b\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]")` — built from a **string** with doubled backslashes, never a regex literal: a `U+2028` escape inside a literal reached Node as the literal character during prototyping (`SyntaxError: Invalid regular expression`), and the string form survives that mangling (Review round 1, finding 9). Unextracted → `::error file=<f>,line=<n>::<f>: line <n>: '# renovate:' marker is not extracted by renovate.json5 matchStrings — <cause>`, the cause picked from what is known: every spanning match failed the whitespace test → `whitespace Renovate's regex engine does not recognize`; a spanning match otherwise (so not first in span) → `a second '# renovate:' marker above the same version: is swallowed as a comment line`; no spanning match but the lines after the marker reach `version:` through comment/blank lines (`commentLinesReachVersion`) → `comment lines do reach version: after it, so the marker's own syntax is at fault (datasource=… depName=…, single spaces, exact spelling)`; otherwise → `only comment lines may sit between the marker and version:`.
  - **Rule 4.** `NEAR = /#[ \t]*renov\w*[ \t]*:[ \t]*(datasource|depName)[ \t]*=/i`, tested **unanchored** against the whole line. Wider than the spec's literal regex: `renov\w*` is what makes `renovetes` catchable (Review Focus 3), and the missing line-start anchor is what makes a marker after `version:` catchable (Review Focus 6; Review round 1, finding 4). `markerAt` stays line-anchored — a trailing marker is a near-marker, not a marker. A line matching `NEAR` but not `markerAt` → `::error file=<f>,line=<n>::<f>: line <n>: marker-like comment Renovate will not see`. Verified 2026-12-02: across the 52 real files the unanchored form hits exactly the 37 real markers and nothing else — the prose in frp-operator, gatus, immich, openbao, hermes-agent and remnawave-admin does not match it.
  - **Output.** Count scanned files, markers and marker files across the scan set; on zero failures print `OK` and `renovate markers: <scanned> files scanned, <markers> markers in <markerFiles> files, all extracted` (Review round 1, finding 11); exit 0. Otherwise exit 1 (errors already on stderr).

- [x] **Step 5: Run the harness, expect all cases `ok` then `PASS`.**
  Run: `bash scripts/test-check-renovate-markers.sh`
  Expected: one `ok <name>` line per function, then `PASS`.

- [x] **Step 6: Run the check on the real tree.**
  Run: `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` (or plain `bash …` where `node` is on PATH)
  Expected: `OK` and `renovate markers: 52 files scanned, 37 markers in 37 files, all extracted`.

- [x] **Step 7: Prove the regex guard on the real files, by hand, not committed.** The script reads `renovate.json5` from the repo root, so swap the file in place and restore it: `cp -f renovate.json5 /tmp/rj.bak && node -e 'const fs=require("fs");fs.writeFileSync("renovate.json5",fs.readFileSync("renovate.json5","utf8").replace("\\\\s+(?:#[^\\\\n]*\\\\s+)*version:","\\\\s+version:"))' && bash scripts/check-renovate-markers.sh; cp -f /tmp/rj.bak renovate.json5` — the spec's §7 item. Anchor on `\\s+(?:#[^\\n]*\\s+)*version:` (the JSON-string form, double backslashes), never on the bare group: the comment block above the regex quotes the same group in single-backslash form, and a bare `replace` edits that comment instead and the check stays green. Verified 2026-12-02 with this exact one-liner: 23 `not extracted` errors — baikal, casdoor, cert-manager, external-secrets, flux-operator-mcp, frpc, gogs, headscale, jellyfin, litellm, nfs-provisioner, oauth2-proxy, open-webui, reflector, remnawave, rustdesk-server-oss, step-certificates, step-issuer, tailscale, traefik, vaultwarden, wg-easy, whoami — the issue's list, verbatim. After the restore, `git status --short renovate.json5` prints nothing.

- [x] **Step 8: Commit**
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

- [x] **Step 1: Add `'renovate.json5'` to both `paths:` lists**, immediately after `- 'scripts/**'`, in `pull_request` and `push` alike (spec §5.3 bullet 2).

- [x] **Step 2: Add the job** with a comment block in the house style of the two sibling jobs:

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

- [x] **Step 3: Validate the YAML parses and the job is where it should be.** Run: `nix-shell shell.nix --run 'yq ".jobs | keys | .[]" .github/workflows/validate-apps.yaml'` (`yq-go` is in `shell.nix`) → the keys list `catalog-categories no-remote-bases detect-changes validate app-components version-lockstep renovate-markers e2e` in that order. Run: `nix-shell shell.nix --run 'REN=renovate.json5 yq "[.on.pull_request.paths, .on.push.paths] | map(contains([strenv(REN)]))" .github/workflows/validate-apps.yaml'` → `- true` twice. (Both forms were checked against yq v4.54: the expression carries no quotes, so it survives the `--run '…'` wrapper; `index("…")` does not.) A YAML file GitHub cannot parse shows up as a zero-job run on push (`CLAUDE.md`), so the PR's check list is the second proof.

- [x] **Step 4: Commit**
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

- [x] **Step 1: Rewrite the example's `version:` comment block** (the four lines after `version: "<upstream app version>"`) so it says *when* the marker is right instead of "keep any renovate annotation OFF it" for every app:

  ```yaml
    # Kustomize type, or lockstep Helm only — see "Image versions"
    # renovate: datasource=docker depName=<org>/<image>
    version: "<upstream app version>"   # e.g. "2.353.0" — ALWAYS the application version actually deployed, never the Helm chart version.
                                        # Kustomize type: the overlay's images[].newTag. Helm type: the pinned chart's baked
                                        # image tag / appVersion — derived, not independent (see "Image versions" above).
  ```

  The "when" note goes on the comment line **above** the marker, not as a trailing comment on the marker line: none of the 37 real markers carries a trailing comment (legal per the regex, but not the house layout), and the example should match the tree — `apps/collie/metadata.yaml` (hint, marker, `version:`, one per line) is the in-tree reference for the recommended layout (Review round 1, finding 15).

  Keep the last two comment lines as they are; drop only the clause `and keep any renovate annotation OFF it (a docker-datasource annotation would drift it past the chart)` and point at "Image versions" for the rule. Then add, directly under the closing ``` of that example (before `> **Self-built apps…**`), the contract note:

  > **Renovate marker contract.** `# renovate: datasource=<docker|github-releases|helm|…> depName=<name>[ registryUrl=<url>][ extractVersion=<regex>]` — field order is fixed; the captured value is the `version:` line (one token, quotes optional, a trailing comment is fine). Own line, **directly above `version:`**. Other hints go **above the marker**: `# serge: notesRepo=…` is grepped anywhere in the file by the AI reviewer, so its position is free — put it before (`apps/collie/metadata.yaml` is the in-tree example). The regex tolerates full comment lines between the marker and `version:` (since #409), so an existing `# serge:` line there is **valid — leave it where it is** (moving it re-publishes the app artifact for nothing). A non-comment line between the two breaks the match and Renovate silently stops tracking the dep — `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` fails on that, and `validate-apps.yaml` runs it on every PR that touches its `paths:` filters (`apps/**`, `components/**`, `infrastructure/system-apps/**`, `scripts/**`, `renovate.json5`) and on the weekly sweep — a PR touching none of those never runs it (Review round 1, finding 14).

- [x] **Step 2: Add the Conventions entry** after `### Image tag — overlay only (Kustomize type)`, in the skill's ❌/✅ form — one heading, one prose paragraph, one ```yaml block holding the WRONG/CORRECT pair, the same shape as the ConfigMap convention above it:

  **Heading:** `### Renovate marker — last comment before ` + backticked `version:` + `, never a second one` (i.e. the heading text is: Renovate marker — last comment before `version:`, never a second one).

  **Prose (one paragraph, verbatim):** The marker is `# renovate: datasource=… depName=…` on its own line. The regex custom manager in `renovate.json5` tolerates *full comment lines* between it and `version:` and nothing else, and Renovate reads a non-match as "nothing to do" — no error, the bump silently becomes image-only and the catalog keeps the old version (#394, fixed by #409). So: put other hints (`# serge: notesRepo=…`, which the AI reviewer greps anywhere in the file) **above** the marker; never a key between the two; never two markers over one `version:`. The layout 23 apps carry today — marker, `# serge:` line, `version:` — **is valid; leave it where it is** (reordering re-publishes 23 artifacts for a comment). Whether an app gets a marker at all is decided under "Image versions". `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` fails on any marker Renovate cannot see; `validate-apps.yaml` runs it on every PR that touches its `paths:` filters (`apps/**`, `components/**`, `infrastructure/system-apps/**`, `scripts/**`, `renovate.json5`) and on the weekly sweep — a PR touching none of those never runs it (Review round 1, finding 14).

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

- [x] **Step 3: One sentence in "Shared components"** (after `Authoring rules and the descriptor format: \`components/README.md\`.`):

  > The same `# renovate:` marker rules apply to `spec.version` in `components/<name>/component.yaml` (Renovate's regex manager covers it; `scripts/check-renovate-markers.sh` checks it).

- [x] **Step 3b: One clause in `components/README.md:19`.** Extend the "Version = native version" bullet's parenthetical: `(Renovate bumps both; the \`# renovate:\` marker sits directly above \`spec.version\`, other hints above it — see the librepod-app skill's "Renovate marker" convention; \`scripts/check-renovate-markers.sh\` checks it)` — the script name is added to the clause so a component author can run the check (and so Step 3d's README hit exists; the first draft of this step omitted it).

- [x] **Step 3c: Add the `renovate.json5` comment line** (spec §5.5, builder's call — worth it: it is the one place a regex editor looks). In the `matchStrings` comment block, after the line `(silently: renovate reads a non-match as "nothing to do").`, add: `// \`scripts/check-renovate-markers.sh\` runs this regex over every marker file in CI (\`validate-apps.yaml\`).`

- [x] **Step 3d: Verify by reading.** `grep -n 'check-renovate-markers' .claude/skills/librepod-app/SKILL.md components/README.md renovate.json5` → 3 hits in the skill (contract note, Conventions prose, Shared components), 1 in README, 1 in `renovate.json5`; `grep -c 'keep any renovate annotation OFF it' .claude/skills/librepod-app/SKILL.md` → `0`. Observed 2026-12-02: 3 / 1 / 1 / 0.

- [x] **Step 4: Commit**
  ```bash
  git add .claude/skills/librepod-app/SKILL.md components/README.md renovate.json5
  git commit -m "docs(skill): document the '# renovate:' marker contract and make the example conditional (#394)"
  ```

---

## Verification (whole branch)

- `bash scripts/test-check-renovate-markers.sh` → `PASS`.
- `nix-shell shell.nix --run 'bash scripts/check-renovate-markers.sh'` → `OK`, `52 files scanned, 37 markers in 37 files, all extracted`.
- `renovate-markers` job present and green on the PR (run 46993547980, 2026-12-02: `OK` / `52 files scanned, 37 markers in 37 files, all extracted`, under `nix-shell`); present in the `push` run after merge.
- No `apps/` or `components/` *manifest* in `git diff --stat master…HEAD` — `components/README.md` (spec Scope) is the one intended exception; the 23 files are untouched.

## Decisions made here (unattended; all overridable)

| Decision | Choice | Why |
|---|---|---|
| Near-miss regex | `#[ \t]*renov\w*[ \t]*:[ \t]*(datasource\|depName)[ \t]*=` — wider than spec §5.1 rule 4's literal | the spec's own `renovetes` fixture is invisible to the spec's regex (verified); this one catches it and stays quiet on all 52 real files, including openbao's "a datasource=helm one would" prose |
| Rule-4 anchor | **unanchored** — `#[ \t]*renov\w*[ \t]*:[ \t]*(datasource\|depName)[ \t]*=` tested anywhere on the line; `markerAt` stays line-anchored | Review round 1, finding 4: the line-start anchor let `version: "1.0.0"   # renovate: …` — the overlay style an author copies into `metadata.yaml` — pass silently, the #394 failure class. The unanchored form was checked against all 52 real files: exactly the 37 real markers, no prose |
| Config lookup scope | the `customType: "regex"` object inside `customManagers`, found by brace-walking the comment-stripped source | the real file has three `managerFilePatterns` arrays; a bare name lookup picks `kustomize:`'s and fails all 52 floor files (verified in prototyping) |
| Marker offset | the `#`'s offset, not the line start | the match begins at `#`; column-0 comparison marked all 37 real markers unextracted (verified) |
| Pattern forms accepted | `/body/` and `/body/i` only; `!…` and globs fail rule 1 | exactly Renovate's `getRegexPredicate` (`string-match.ts`); fail loudly rather than guess |
| Rule-1 messages | one per cause: no regex manager, more than one, an empty array, a non-`/regex/` pattern | Review round 1, finding 10: one message for three different config states did not explain the red run |
| Exotic-whitespace class | `new RegExp("[\\u000b …\\ufeff]")` — a **string** with doubled backslashes, never a regex literal | Review round 1, finding 9: `\u` escapes inside a regex *literal* still reached Node as the literal character in prototyping (`SyntaxError: Invalid regular expression`); the string form survives that mangling |
| Pre-#409 regression case | asserts `between` fails, `adjacent` **and** `blank` still pass | Review round 1, finding 3: the earlier row was wrong — the remaining `\s+` matches the blank line's `\n\n  `, so a blank line was always tolerated (verified: pre-#409 regex matches the `blank` fixture, 1 match) |
| Harness config rewrites | `node -e` with `replace`, anchored on the `…version:` tail, not `sed` | the `\\s`/`\\n` backslash nesting defeated `sed`; and the config's own comment quotes the group, so a bare first-occurrence replace edits the comment (verified: zero failures, silently green) |
| Explicit-file mode | rules 1's config checks run, the floor check does not; arguments resolve against the caller's `$PWD` (captured before the `cd`) | a broken config must never pass; the floor is a property of the tree, not of one file. Review round 1, finding 12: resolved after the `cd`, a relative path from a subdirectory would be read against the repo root |
| Summary line | `52 files scanned, 37 markers in 37 files, all extracted` — not `37 files` | Review round 1, finding 11: the old line counted marker files and read as if 37 files were scanned |
| Docs verification | by reading + grep | no prose linter in the repo; a test would test nothing |
| *(final review)* Rule-3 tails | one per cause: non-comment line in between / second marker / exotic whitespace / the marker's own syntax | a red run must explain itself (the rule-1 principle); the old single tail blamed the lines between for a malformed marker and for a stacked one |
| *(final review)* Annotations | `file=<path>,line=<n>` for rules 3–4 | GitHub pins the annotation to the line; the spec's `file=<path>::` shape was the floor, not a ceiling |
| *(final review)* Config reader | bare **or quoted** keys; a literal that does not decode fails as rule 1; `matchStringsStrategy` other than `any` fails as rule 1 | Renovate accepts `"customType": "regex"` and JSON5-only escapes; `combination`/`recursive` have semantics the script does not model |
| *(final review, deferred)* Rule-4 word | kept `renov\w*:` (spec shape); not widened to `r[\w-]*:` / `datasource\b` | the widening is quiet on today's tree but widens past the spec and toward prose (`# ref: datasource …`); a follow-up if a real miss ever shows up |
| Plan structure | 3 tasks; script+harness as one | a reviewer could not reject the harness while approving the script it tests |
| *(build)* `markerAt` shape | Renovate's literal prefix `^[ \t]*# renovate: datasource=` (case-sensitive, single spaces), not `#[ \t]*renovate:[ \t]*datasource=` | a spacing variant (`#renovate:`, `# renovate:  `) is a Renovate non-match: reported by rule 4 as "marker-like … will not see" (true) instead of rule 3's "only comment lines may sit between" (false); still red either way; `near_miss_variants` pins it |
| *(build)* `stacked` / `two-markers` mode | explicit file, not scan | "exactly one error" cannot hold while other failing fixtures share the tree |
| *(build)* Extra harness cases | `explicit_missing_file_fails`, `config_with_broken_matchstring_fails`, two spacing near-miss variants | rule 1 promises one message per fault and an unreadable explicit path must fail, not crash — each needs its own red |
| *(build)* renovate.json5 comment | three lines, not one | one line of 100+ characters broke the file's comment width; content as planned |
