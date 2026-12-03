#!/usr/bin/env bash
# Test harness for scripts/check-renovate-markers.sh. Run from the repo root:
#   nix-shell shell.nix --run 'bash scripts/test-check-renovate-markers.sh'
# Needs node and git on PATH.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

# Fresh fixture tree: the script under test, one metadata.yaml per fixture app,
# one component, and a renovate.json5 written as JSON5 (unquoted keys, trailing
# commas, // comments) with two decoys — a kustomize.managerFilePatterns BEFORE
# customManagers, and a comment INSIDE the matchStrings array carrying quotes,
# brackets, a marker and the comment-tolerance group in single-backslash form.
new_tree() {
  T="$TMP/tree"; rm -rf "$T"
  mkdir -p "$T/scripts"
  git -C "$T" init -q   # the scan set comes from git ls-files (tracked + untracked, not ignored)
  cp "$REPO_ROOT/scripts/check-renovate-markers.sh" "$T/scripts/"
  cat > "$T/renovate.json5" <<'EOF'
{
  extends: ["config:recommended"],
  // decoy: appears BEFORE customManagers — the regex manager's list is the one to read
  kustomize: { managerFilePatterns: ["/apps/.*/overlays/.*/kustomization\\.ya?ml/",], },
  customManagers: [{ customType: "regex",
    managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",],
    matchStrings: [
      // decoy: "not a pattern" with [brackets] and "# renovate: datasource=x depName=y" (?:#[^\n]*\s+)*
      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+)(?: registryUrl=(?<registryUrl>\\S+))?(?: extractVersion=(?<extractVersion>\\S+))?\\s+(?:#[^\\n]*\\s+)*version:\\s*\"?(?<currentValue>[^\"\\s]+)\"?",
    ], },]
}
EOF

  mkf() { # <relpath> <spec lines...> — a minimal spec block
    local f="$T/$1"; shift
    mkdir -p "$(dirname "$f")"
    { echo "spec:"; printf '  %s\n' "$@"; } > "$f"
  }
  mkf apps/adjacent/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'version: "1.0.0"'
  mkf apps/between/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' '# serge: notesRepo=sabre-io/Baikal' 'version: "1.0.0"'
  mkf apps/blank/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' '' 'version: "1.0.0"'
  mkf apps/trailing/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'version: "6.7.9"   # tracks fireflyiii/core'
  mkf apps/key-between/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'displayName: "X"' 'version: "1.0.0"'
  mkf apps/no-version/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'displayName: "X"'
  mkf apps/near-miss/metadata.yaml \
    '# renovetes: datasource=docker depName=a/b' 'version: "1.0.0"'
  mkf apps/trailing-marker/metadata.yaml \
    'version: "1.0.0"   # renovate: datasource=docker depName=a/b'
  mkf apps/stacked/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' '# renovate: datasource=docker depName=a/two' 'version: "1.0.0"'
  mkdir -p "$T/apps/exotic-ws"
  { echo "spec:"; echo "  # renovate: datasource=docker depName=a/one"
    node -e 'process.stdout.write("\u00a0\n")'; echo '  version: "1.0.0"'; } > "$T/apps/exotic-ws/metadata.yaml"
  mkf apps/prose/metadata.yaml \
    '# bakes operator v0.15.0; no lockstep, so no renovate annotation — move both' \
    '# by hand; a datasource=helm one would write chart numbers into an app field' 'version: "0.15.0"'
  mkf apps/two-markers/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'version: "1.0.0"' 'other:' \
    '# renovate: datasource=docker depName=a/two' 'displayName: "X"' 'version: "2.0.0"'
  mkf apps/unmarked/metadata.yaml 'version: "1.0.0"'
  mkf apps/two-good/metadata.yaml \
    '# renovate: datasource=docker depName=a/one' 'version: "1.0.0"' 'other:' \
    '# renovate: datasource=docker depName=a/two' 'version: "2.0.0"'
  mkf apps/malformed/metadata.yaml \
    '# renovate: datasource=docker' 'version: "1.0.0"'
  mkf components/c/component.yaml \
    '# renovate: datasource=docker depName=a/comp' 'version: "v1.104.2"'
}

run() { ( cd "$T" && bash scripts/check-renovate-markers.sh "$@" ) 2>"$TMP/err" >"$TMP/out" && RC=0 || RC=$?; }
expect_fail() { # <label> <stderr pattern>
  local label="$1" pat="$2"
  run
  [ "$RC" -eq 1 ] || fail "$label: expected exit 1, got $RC ($(cat "$TMP/err"))"
  grep -q -- "$pat" "$TMP/err" || fail "$label: stderr lacks '$pat': $(cat "$TMP/err")"
}
expect_pass() { # <label> [file] — exit 0, OK + summary on stdout
  local label="$1"; shift
  run "$@"
  [ "$RC" -eq 0 ] || fail "$label: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q '^OK$' "$TMP/out" || fail "$label: no OK: $(cat "$TMP/out" "$TMP/err")"
}
cfg_sub() { # <from> <to> — literal substring replace in the fixture renovate.json5 (node, not sed: the backslashes fight it)
  CFG="$T/renovate.json5" FROM="$1" TO="$2" node -e '
    const fs = require("fs"); const f = process.env.CFG;
    const s = fs.readFileSync(f, "utf8"), from = process.env.FROM, to = process.env.TO;
    if (!s.includes(from)) throw new Error("cfg_sub: anchor not found: " + from);
    fs.writeFileSync(f, s.replace(from, () => to));'
}
clean_tree() { new_tree; rm -rf "$T"/apps/{key-between,no-version,near-miss,trailing-marker,stacked,exotic-ws,two-markers,malformed}; }
SUMMARY='renovate markers: 8 files scanned, 7 markers in 6 files, all extracted'  # adjacent, between, blank, trailing, two-good, prose, unmarked, components/c

clean_tree_passes() {
  clean_tree; run
  [ "$RC" -eq 0 ] || fail "clean_tree: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q '^OK$' "$TMP/out" || fail "clean_tree: no OK: $(cat "$TMP/out")"
  grep -q "^$SUMMARY\$" "$TMP/out" || fail "clean_tree: summary mismatch: $(cat "$TMP/out")"
}
key_between_fails() {
  new_tree; expect_fail key_between "apps/key-between/metadata.yaml: line 2: '# renovate:' marker is not extracted"
  grep -q '^::error file=apps/key-between/metadata.yaml,line=2::' "$TMP/err" || fail "key_between: annotation lacks file=,line=: $(head -1 "$TMP/err")"
}
no_version_fails() {
  new_tree; expect_fail no_version "apps/no-version/metadata.yaml: line 2: .*not extracted"
}
serge_between_passes() { new_tree; expect_pass serge_between apps/between/metadata.yaml; }
blank_line_between_passes() { new_tree; expect_pass blank_line apps/blank/metadata.yaml; }
trailing_comment_passes() { new_tree; expect_pass trailing_comment apps/trailing/metadata.yaml; }
near_miss_fails() {
  new_tree; expect_fail near_miss "apps/near-miss/metadata.yaml: line 2: marker-like comment Renovate will not see"
}
near_miss_variants() {  # spacing and case the real matchString (no i flag) cannot see either
  new_tree
  for v in '# renovate : datasource=docker depName=a/b' '# renovate:depName=a/b' '# Renovate: datasource=docker depName=a/b' \
           '#renovate: datasource=docker depName=a/b' '# renovate:  datasource=docker depName=a/b' \
           '# renovate datasource=docker depName=a/b'; do
    mkf apps/near-miss/metadata.yaml "$v" 'version: "1.0.0"'
    expect_fail "near_miss_variant[$v]" "apps/near-miss/metadata.yaml: line 2: marker-like comment Renovate will not see"
  done
}
trailing_marker_fails() {  # the overlay `newTag: … # renovate:` style copied into metadata.yaml: a Renovate non-match
  new_tree; expect_fail trailing_marker "apps/trailing-marker/metadata.yaml: line 2: marker-like comment Renovate will not see"
  grep -q 'trailing-marker.*not extracted' "$TMP/err" && fail "trailing_marker: reported as a marker (rule 3), expected rule 4"
  return 0
}
explicit_path_from_subdir() {  # relative paths resolve against the caller's directory, not the repo root
  new_tree
  ( cd "$T/scripts" && bash check-renovate-markers.sh ../apps/between/metadata.yaml ) 2>"$TMP/err" >"$TMP/out" && RC=0 || RC=$?
  [ "$RC" -eq 0 ] || fail "explicit_from_subdir: expected exit 0, got $RC ($(cat "$TMP/err"))"
  ( cd "$T/scripts" && bash check-renovate-markers.sh ../apps/key-between/metadata.yaml ) 2>"$TMP/err" >"$TMP/out" && RC=0 || RC=$?
  [ "$RC" -eq 1 ] || fail "explicit_from_subdir_broken: expected exit 1, got $RC"
  grep -q 'apps/key-between/metadata.yaml: line 2:' "$TMP/err" || fail "explicit_from_subdir_broken: $(cat "$TMP/err")"
  grep -q '\.\./apps' "$TMP/err" && fail "explicit_from_subdir_broken: path not repo-relative: $(cat "$TMP/err")"
  return 0
}
explicit_missing_file_fails() {  # expect_fail is scan-mode only; run with the file
  new_tree; run apps/none/metadata.yaml
  [ "$RC" -eq 1 ] || fail "missing_file: expected exit 1, got $RC ($(cat "$TMP/err"))"
  grep -q 'apps/none/metadata.yaml: cannot read' "$TMP/err" || fail "missing_file: $(cat "$TMP/err")"
}
stacked_fails_on_second_line_only() {  # explicit file: "exactly one error" needs the fixture alone
  new_tree; run apps/stacked/metadata.yaml
  [ "$RC" -eq 1 ] || fail "stacked: expected exit 1, got $RC"
  [ "$(grep -c 'not extracted' "$TMP/err")" -eq 1 ] || fail "stacked: expected one error: $(cat "$TMP/err")"
  grep -q "apps/stacked/metadata.yaml: line 3: .*a second '# renovate:' marker" "$TMP/err" || fail "stacked: line 3 + stacking tail not named: $(cat "$TMP/err")"
  ! grep -q 'line 2:' "$TMP/err" || fail "stacked: line 2 wrongly named: $(cat "$TMP/err")"
}
malformed_marker_names_its_own_syntax() {  # comment lines do reach version: after it — the marker itself is at fault
  new_tree; run apps/malformed/metadata.yaml
  [ "$RC" -eq 1 ] || fail "malformed: expected exit 1, got $RC"
  grep -q "apps/malformed/metadata.yaml: line 2: .*marker's own syntax" "$TMP/err" || fail "malformed: $(cat "$TMP/err")"
  ! grep -q 'only comment lines may sit' "$TMP/err" || fail "malformed: misleading tail: $(cat "$TMP/err")"
}
two_valid_markers_pass() {  # both markers in one file are extracted, not just the first match
  new_tree; expect_pass two_good apps/two-good/metadata.yaml
  grep -q '^renovate markers: 1 files scanned, 2 markers in 1 files, all extracted$' "$TMP/out" \
    || fail "two_good: summary mismatch: $(cat "$TMP/out")"
}
second_matchstring_extracts() {  # spec §8: all matchStrings run and the matches are unioned
  new_tree
  cfg_sub '      "# renovate: datasource=' '      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+) registryUrl=(?<registryUrl>\\S+)\\s+version:\\s*\"?(?<currentValue>[^\"\\s]+)\"?",
      "# renovate: datasource='
  expect_pass second_matchstring apps/adjacent/metadata.yaml
}
exotic_whitespace_fails() {
  new_tree; expect_fail exotic_ws "apps/exotic-ws/metadata.yaml: line 2: .*whitespace Renovate's regex engine does not recognize"
}
exotic_ws_in_comment_text_passes() {  # RE2's [^\n]* eats any character; only the \s runs are ASCII-only
  new_tree
  { echo "spec:"; echo "  # renovate: datasource=docker depName=a/one"
    node -e 'process.stdout.write("  # serge: note\u00a0with nbsp\n")'; echo '  version: "1.0.0"'; } > "$T/apps/between/metadata.yaml"
  expect_pass exotic_ws_comment apps/between/metadata.yaml
}
explicit_path_renovate_ignores_fails() {  # an overlay / out-of-scope file is never read by the regex manager: no false green
  new_tree
  for p in apps/adjacent/overlays/zz.yaml docs/apps/x/metadata.yaml; do
    mkf "$p" '# renovate: datasource=docker depName=a/one' 'version: "1.0.0"'
    run "$p"
    [ "$RC" -eq 1 ] || fail "renovate_ignores[$p]: expected exit 1, got $RC ($(cat "$TMP/out"))"
    grep -q "$p: Renovate does not read this file" "$TMP/err" || fail "renovate_ignores[$p]: $(cat "$TMP/err")"
  done
}
scan_skips_out_of_scope_and_ignored() {  # packageRules disables non-apps/components; gitignored scratch is not Renovate's
  clean_tree
  mkf docs/apps/x/metadata.yaml '# renovate: datasource=docker depName=a/one' 'displayName: "X"'
  mkf apps/scratch/metadata.yaml '# renovate: datasource=docker depName=a/one' 'displayName: "X"'
  echo 'apps/scratch/' > "$T/.gitignore"
  run
  [ "$RC" -eq 0 ] || fail "out_of_scope: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q "^$SUMMARY\$" "$TMP/out" || fail "out_of_scope: summary mismatch: $(cat "$TMP/out")"
}
crlf_and_ws_lines_skip_to_syntax_cause() {  # whitespace-only / CRLF lines are what \s+ skips: blame the marker, not them
  new_tree
  printf 'spec:\r\n  # renovate: datasource=docker\r\n   \r\n  # serge: x\r\n  version: "1.0.0"\r\n' > "$T/apps/malformed/metadata.yaml"
  run apps/malformed/metadata.yaml
  [ "$RC" -eq 1 ] || fail "crlf: expected exit 1, got $RC"
  grep -q "marker's own syntax" "$TMP/err" || fail "crlf: $(cat "$TMP/err")"
}
crlf_valid_marker_passes() {
  new_tree
  printf 'spec:\r\n  # renovate: datasource=docker depName=a/one\r\n  # serge: x\r\n  version: "1.0.0"\r\n' > "$T/apps/adjacent/metadata.yaml"
  expect_pass crlf_valid apps/adjacent/metadata.yaml
}
config_single_quoted_escapes_pass() {  # JSON5 '…\'…"…' is valid; Renovate accepts it, so must this check
  new_tree
  cfg_sub '      "# renovate: datasource=' "      '# never \\'matches\\' \"here\"',
      \"# renovate: datasource="
  expect_pass single_quoted apps/adjacent/metadata.yaml
}
prose_passes() { new_tree; expect_pass prose apps/prose/metadata.yaml; }
two_markers_names_only_broken() {  # explicit file: "exactly one error" needs the fixture alone
  new_tree; run apps/two-markers/metadata.yaml
  [ "$RC" -eq 1 ] || fail "two_markers: expected exit 1, got $RC"
  [ "$(grep -c 'not extracted' "$TMP/err")" -eq 1 ] || fail "two_markers: expected one error: $(cat "$TMP/err")"
  grep -q 'apps/two-markers/metadata.yaml: line 5:' "$TMP/err" || fail "two_markers: line 5 not named: $(cat "$TMP/err")"
}
unmarked_passes() { new_tree; expect_pass unmarked apps/unmarked/metadata.yaml; }
component_passes() { new_tree; expect_pass component components/c/component.yaml; }
config_regression_pre409_regex() {  # drop the comment-tolerance group: only `between` relied on it
  new_tree
  cfg_sub '\\s+(?:#[^\\n]*\\s+)*version:' '\\s+version:'
  run
  [ "$RC" -eq 1 ] || fail "pre409: expected exit 1, got $RC"
  grep -q 'apps/between/metadata.yaml: line 2: .*not extracted' "$TMP/err" || fail "pre409: between not named: $(cat "$TMP/err")"
  ! grep -q 'apps/adjacent/' "$TMP/err" || fail "pre409: adjacent wrongly named: $(cat "$TMP/err")"
  ! grep -q 'apps/blank/' "$TMP/err" || fail "pre409: blank wrongly named (the remaining \\s+ matches a blank line): $(cat "$TMP/err")"
}
patterns_narrowed_fails() {
  new_tree
  cfg_sub ', "/components/.*/component\\.yaml/"' ''
  expect_fail patterns_narrowed "managerFilePatterns no longer covers components/c/component.yaml"
}
config_without_regex_manager_fails() {
  new_tree; printf '{ extends: ["config:recommended"], }\n' > "$T/renovate.json5"
  expect_fail no_manager 'no customType: "regex" manager'
}
config_with_two_regex_managers_fails() {
  new_tree
  cfg_sub '    ], },]' '    ], }, { customType: "regex", matchStrings: ["x"], },]'
  expect_fail two_managers 'has 2 customType: "regex" managers; this check reads exactly one'
}
config_with_empty_matchstrings_fails() {
  new_tree
  cfg_sub 'matchStrings: [' 'matchStrings: [], unused: ['
  expect_fail empty_matchstrings 'regex custom manager has an empty matchStrings'
}
config_with_broken_matchstring_fails() {
  new_tree
  cfg_sub '(?<datasource>\\S+)' '(?<datasource>\\S+'   # unterminated group
  expect_fail broken_matchstring 'matchStrings entry does not compile'
}
pattern_flag_i_passes() {  # /i must be HONOURED, not merely accepted: an uppercase pattern only matches with it
  clean_tree
  cfg_sub '"/apps/.*/metadata\\.yaml/"' '"/APPS\\/.*\\/METADATA\\.yaml/i"'
  run
  [ "$RC" -eq 0 ] || fail "pattern_flag_i: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q "^$SUMMARY\$" "$TMP/out" || fail "pattern_flag_i: summary mismatch: $(cat "$TMP/out")"
}
pattern_glob_fails_loudly() {
  new_tree
  cfg_sub '"/apps/.*/metadata\\.yaml/"' '"apps/**/metadata.yaml"'
  expect_fail glob 'apps/\*\*/metadata\.yaml" is not a /regex/ pattern'
}
pattern_negated_fails_loudly() {  # Review Focus 5: `!…` is a form Renovate accepts and this check refuses loudly
  new_tree
  cfg_sub '"/apps/.*/metadata\\.yaml/"' '"!/apps/.*/metadata\\.yaml/"'
  expect_fail negated 'managerFilePatterns: "!/apps/'
}
config_with_empty_patterns_fails() {
  new_tree
  cfg_sub 'managerFilePatterns: ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",]' 'managerFilePatterns: [],'
  expect_fail empty_patterns 'regex custom manager has an empty managerFilePatterns'
}
config_with_quoted_keys_passes() {  # JSON5 allows "key": — Renovate accepts it, so must this check
  clean_tree
  cat > "$T/renovate.json5" <<'EOF'
{
  "extends": ["config:recommended"],
  "kustomize": { "managerFilePatterns": ["/apps/.*/overlays/.*/kustomization\\.ya?ml/",], },
  "customManagers": [{ "customType": "regex",
    "managerFilePatterns": ["/apps/.*/metadata\\.yaml/", "/components/.*/component\\.yaml/",],
    "matchStrings": [
      "# renovate: datasource=(?<datasource>\\S+) depName=(?<depName>\\S+)(?: registryUrl=(?<registryUrl>\\S+))?(?: extractVersion=(?<extractVersion>\\S+))?\\s+(?:#[^\\n]*\\s+)*version:\\s*\"?(?<currentValue>[^\"\\s]+)\"?",
    ], },]
}
EOF
  run
  [ "$RC" -eq 0 ] || fail "quoted_keys: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q "^$SUMMARY\$" "$TMP/out" || fail "quoted_keys: summary mismatch: $(cat "$TMP/out")"
}
config_with_bad_escape_fails_with_annotation() {  # \q is not a JSON escape: a loud rule-1 failure, never a stack trace
  new_tree
  cfg_sub '      "# renovate: datasource=' '      "# \q renovate: datasource='
  expect_fail bad_escape 'renovate.json5: cannot decode'
  grep -q '^::error file=renovate.json5::' "$TMP/err" || fail "bad_escape: no annotation: $(cat "$TMP/err")"
  ! grep -q 'at .*node:internal' "$TMP/err" || fail "bad_escape: stack trace leaked: $(cat "$TMP/err")"
  return 0
}
config_with_strategy_fails_loudly() {  # combination/recursive have semantics this check does not model
  new_tree
  cfg_sub 'customType: "regex",' 'customType: "regex", matchStringsStrategy: "combination",'
  expect_fail strategy 'matchStringsStrategy: "combination".*this check models only "any"'
}

for t in clean_tree_passes key_between_fails no_version_fails \
         serge_between_passes blank_line_between_passes trailing_comment_passes \
         near_miss_fails near_miss_variants trailing_marker_fails \
         explicit_path_from_subdir explicit_missing_file_fails \
         stacked_fails_on_second_line_only malformed_marker_names_its_own_syntax \
         two_valid_markers_pass second_matchstring_extracts \
         exotic_whitespace_fails exotic_ws_in_comment_text_passes prose_passes \
         explicit_path_renovate_ignores_fails scan_skips_out_of_scope_and_ignored \
         crlf_and_ws_lines_skip_to_syntax_cause crlf_valid_marker_passes config_single_quoted_escapes_pass \
         two_markers_names_only_broken unmarked_passes component_passes \
         config_regression_pre409_regex patterns_narrowed_fails \
         config_without_regex_manager_fails config_with_two_regex_managers_fails \
         config_with_empty_matchstrings_fails config_with_empty_patterns_fails \
         config_with_broken_matchstring_fails config_with_bad_escape_fails_with_annotation \
         config_with_quoted_keys_passes config_with_strategy_fails_loudly \
         pattern_flag_i_passes pattern_glob_fails_loudly pattern_negated_fails_loudly; do
  "$t"; echo "ok $t"
done
echo PASS
