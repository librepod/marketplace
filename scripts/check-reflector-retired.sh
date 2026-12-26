#!/usr/bin/env bash
# Usage: bash scripts/check-reflector-retired.sh
# Asserts that Reflector stays retired (#458). It is no longer a platform
# component: an app that still relies on it works only while a mirrored object
# happens to hold content, and its pod fails on the next restart with Flux and
# Helm both green. Three rules:
#   1. No file under apps/ or infrastructure/ carries Reflector wiring:
#      a `reflector.v1.k8s.emberstack.com/*` annotation key or
#      `reflection-auto*`. Full-line comments are skipped (history notes).
#   2. `step-certificates-certs` is a Secret synced from openbao by an
#      ExternalSecret, never mounted through `configMap:` /
#      `existingConfigMap:` (the pre-retirement shape: an empty stub ConfigMap
#      that Reflector filled). Reads the indent of the mapping, so the Secret
#      forms (`secret:`, `secretName:`, `existingSecret:`) stay legal.
#   3. Every apps/<app>/metadata.yaml `templates.source` takes its artifact ref
#      from the catalog: `tag: "__VERSION__"`, or a `semver:` range containing
#      __VERSION__. scripts/generate-catalog.sh fills the sentinel from
#      spec.version; a literal tag makes every fresh install pull that fixed
#      artifact, whatever the catalog advertises.
#
# Needs only grep, findutils and awk (POSIX subset — CI's awk is mawk).
# Failures are GitHub annotations, ::error file=<path>,line=<n> on stderr
# (workflow commands read them from there); every offence is reported, exit 1
# if any.
set -uo pipefail
cd "$(dirname "$0")/.."
STATUS=0

# Rules 1 + 2: one awk pass over every text file.
grep -rIlZ '' apps infrastructure | xargs -0 -r awk '
  function ind() { return match($0, /[^ \t]/) - 1 }
  function fail(msg) {
    printf "::error file=%s,line=%d::%s:%d: %s: %s\n", FILENAME, FNR, FILENAME, FNR, msg, $0
    bad = 1
  }
  FNR == 1 { key = -1 }                       # indent of the configMap: key we are inside; -1 = none
  /^[ \t]*$/ { next }
  /^[ \t]*#/ { next }
  /reflector\.v1\.k8s\.emberstack\.com|reflection-auto/ {
    fail("Reflector wiring is retired — distribute the CA with an ExternalSecret (externalsecret-ca.yaml)")
  }
  key >= 0 && ind() > key && /step-certificates-certs/ {
    fail("step-certificates-certs is a Secret synced by ESO, not a ConfigMap — mount it with secret:/secretName:")
  }
  key >= 0 && ind() <= key { key = -1 }
  /^[ \t]*-?[ \t]*(configMap|existingConfigMap):/ {
    if ($0 ~ /step-certificates-certs/) {
      fail("step-certificates-certs is a Secret synced by ESO, not a ConfigMap — mount it with secret:/secretName:")
    }
    key = ind()
  }
  END { exit bad }
' >&2 || STATUS=1

# Rule 3: the templates.source block (same extraction as generate-catalog.sh:
# from `    source: |` to the next 4-space key).
for m in apps/*/metadata.yaml; do
  [ -e "$m" ] || continue
  awk '
    function fail(v) {
      printf "::error file=%s,line=%d::%s:%d: templates.source pins artifact ref \"%s\" — use __VERSION__ (generate-catalog.sh fills it from spec.version)\n", FILENAME, FNR, FILENAME, FNR, v
      bad = 1
    }
    /^    source: \|/ { inb = 1; next }
    inb && /^    [a-z]/ { inb = 0 }
    inb && !/^[ \t]*#/ && /^[ \t]*(tag|semver):/ {
      kind = ($0 ~ /^[ \t]*tag:/) ? "tag" : "semver"
      val = $0
      sub(/^[ \t]*(tag|semver):[ \t]*/, "", val)
      sub(/[ \t]*(#.*)?$/, "", val)
      gsub(/["\047]/, "", val)
      if (kind == "tag" && val != "__VERSION__" || kind == "semver" && !index(val, "__VERSION__")) fail(val)
    }
    END { exit bad }
  ' "$m" >&2 || STATUS=1
done

[ "$STATUS" -eq 0 ] && echo "OK: no Reflector wiring under apps/ or infrastructure/; every templates.source ref follows __VERSION__"
exit "$STATUS"
