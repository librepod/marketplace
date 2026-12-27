#!/usr/bin/env bash
# Usage: bash scripts/check-reflector-retired.sh
# Asserts that Reflector stays retired (#458). An app still wired to it works
# only while a mirrored object happens to hold content, then its pod fails on
# the next restart with Flux and Helm both green. Fails on:
#   1. Reflector wiring under apps/ or infrastructure/: a
#      `reflector.v1.k8s.emberstack.com/*` annotation key or `reflection-auto*`.
#   2. `step-certificates-certs` mounted through `configMap:` /
#      `existingConfigMap:` — it is a Secret synced from openbao by ESO. The
#      mount is read by indent, so `secret:` / `secretName:` stay legal.
#   3. A `tag:` / `semver:` line in apps/<app>/metadata.yaml without
#      __VERSION__ (every such line is a templates.source artifact ref today):
#      generate-catalog.sh fills the sentinel from spec.version, so a literal
#      tag makes every fresh install pull that artifact, whatever the catalog
#      advertises.
# Needs grep and awk only (POSIX subset — CI's awk is mawk). Exit 1 on any hit.
set -uo pipefail
cd "$(dirname "$0")/.."
STATUS=0
MSG='step-certificates-certs is a Secret synced by ESO — mount it with secret:/secretName:, not configMap:'

echo 'Reflector wiring under apps/ and infrastructure/ (must be empty):' >&2
grep -rnIE 'reflector\.v1\.k8s\.emberstack\.com|reflection-auto' apps infrastructure >&2 && STATUS=1

echo 'step-certificates-certs mounted as a ConfigMap (must be empty):' >&2
grep -rIlZ '' apps infrastructure | xargs -0 -r awk -v MSG="$MSG" '
  function ind() { return match($0, /[^ \t]/) - 1 }
  function fail() { print FILENAME ":" FNR ": " $0 " — " MSG; bad = 1 }
  FNR == 1 { key = -1 }                     # indent of the configMap: mapping we are inside; -1 = none
  /^[ \t]*$/ || /^[ \t]*#/ { next }
  key >= 0 && ind() > key && /step-certificates-certs/ { fail() }
  key >= 0 && ind() <= key { key = -1 }
  /^[ \t]*-?[ \t]*(configMap|existingConfigMap):/ { if ($0 ~ /step-certificates-certs/) fail(); key = ind() }
  END { exit bad }
' >&2 || STATUS=1

echo 'artifact ref without __VERSION__ in apps/*/metadata.yaml (must be empty):' >&2
grep -nE '^[[:space:]]+(tag|semver):' apps/*/metadata.yaml | grep -v __VERSION__ >&2 && STATUS=1

[ "$STATUS" -eq 0 ] && echo 'OK: no Reflector wiring, no ConfigMap mount of step-certificates-certs, every artifact ref follows __VERSION__'
exit "$STATUS"
