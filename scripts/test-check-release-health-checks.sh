#!/usr/bin/env bash
# Test harness for scripts/check-release-health-checks.sh. Run from the repo root:
#   bash scripts/test-check-release-health-checks.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

# Fixture tree holding only the script under test; each case gets its own apps/<case>/metadata.yaml.
T="$TMP/tree"
mkdir -p "$T/scripts" "$T/apps"
cp "$REPO_ROOT/scripts/check-release-health-checks.sh" "$T/scripts/"
cd "$T"

mk() { # mk <case> <release-block-lines…>
  local c=$1; shift
  mkdir -p "apps/$c"
  { echo 'spec:'; echo '  templates:'; echo '    source: |'
    echo '      wait: true'
    echo '      # healthChecks: mentioned in a comment only'
    printf '    release: |\n'; for l in "$@"; do printf '      %s\n' "$l"; done
    echo '    kustomization: |'
    echo '      healthChecks:'
    echo '  version: "1.0"'
  } > "apps/$c/metadata.yaml"
}
run() { bash scripts/check-release-health-checks.sh "$@"; }
out() { run "$@" 2>&1 || true; }

mk inert   'wait: true' 'healthChecks:'
mk fixed   'wait: false' 'healthChecks:'
mk plain   'wait: true'
mk comment '# wait: true' 'healthChecks:'
mk trailing 'wait: true   # trailing comment' 'healthChecks:'
mk quoted  'wait: "true"' 'healthChecks:'
mk cmid    'wait: true' '# a comment between the two' 'healthChecks:'

# default scan: only the inert shapes fail, each named by file and line
got="$(run 2>&1 >/dev/null | LC_ALL=C sort || true)"
want="$(printf '::error file=apps/inert/metadata.yaml,line=8::release declares healthChecks under wait: true — Flux ignores healthChecks when wait is true; use wait: false (#459)\n::error file=apps/trailing/metadata.yaml,line=8::release declares healthChecks under wait: true — Flux ignores healthChecks when wait is true; use wait: false (#459)\n::error file=apps/quoted/metadata.yaml,line=8::release declares healthChecks under wait: true — Flux ignores healthChecks when wait is true; use wait: false (#459)\n::error file=apps/cmid/metadata.yaml,line=9::release declares healthChecks under wait: true — Flux ignores healthChecks when wait is true; use wait: false (#459)' | LC_ALL=C sort)"
[ "$(printf '%s\n' "$got")" = "$want" ] || fail "default scan:
want: $want
got:  $got"

# quoted "true" is wait: true to YAML, so it must fail; fixed/plain/comment must pass on their own
for c in fixed plain comment; do
  run "apps/$c/metadata.yaml" || fail "$c should pass"
done
for c in inert trailing quoted cmid; do
  if run "apps/$c/metadata.yaml" 2>/dev/null; then fail "$c should fail"; fi
done

# explicit path that does not exist fails instead of passing on an empty scan
if run apps/nope/metadata.yaml 2>/dev/null; then fail "missing file should fail"; fi

# the real tree passes
run "$REPO_ROOT"/apps/*/metadata.yaml || fail "real apps/*/metadata.yaml should pass"

echo "PASS: check-release-health-checks"
