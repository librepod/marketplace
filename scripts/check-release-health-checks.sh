#!/usr/bin/env bash
# Usage: bash scripts/check-release-health-checks.sh [<file>…]
# Fails a templates.release that declares healthChecks under wait: true.
#
# Flux ignores spec.healthChecks whenever spec.wait is true
# (https://fluxcd.io/flux/components/kustomize/kustomizations/#wait), so that
# combination reads like a health check and asserts nothing — the shape #459
# was first proposed in. wait: false + healthChecks is the only form that
# checks something (docs/DECISIONS_LOG.md row 21).
#
# Each block literal (key: |) is judged on its own, so a `wait: true` in one
# template block and a `healthChecks:` in another do not combine. Commented
# lines do not count.
#
# With no arguments, scans every apps/*/metadata.yaml; with explicit paths,
# checks exactly those (relative to the caller's directory). Failures are
# GitHub annotations, ::error file=<path>,line=<n> on stderr; exit 0 = nothing
# inert.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  cd "$(dirname "$0")/.."
  set -- apps/*/metadata.yaml
fi

status=0
for f in "$@"; do
  if [ ! -f "$f" ]; then
    echo "::error file=$f::no such file" >&2
    status=1
    continue
  fi
  # state[1..3] = block key, key indent, line number of `wait: true`;
  # state[4]   = line number of `healthChecks:`
  awk -v f="$f" '
    function report() {
      if (state[3] && state[4]) {
        printf "::error file=%s,line=%d::%s declares healthChecks under wait: true — Flux ignores healthChecks when wait is true; use wait: false (#459)\n", f, state[4], state[1] > "/dev/stderr"
        bad = 1
      }
    }
    function in_block() { return state[1] != "" && (match($0, /^[ \t]*$/) || indent > state[2]) }
    {
      line = $0
      stripped = line
      sub(/^[ \t]*/, "", stripped)
      indent = length(line) - length(stripped)
      if (in_block()) {
        if (stripped !~ /^#/) {
          if (state[3] == 0 && stripped ~ /^wait:[ \t]*"?true"?([ \t]|#|$)/) state[3] = NR
          if (state[4] == 0 && stripped ~ /^healthChecks:/)                state[4] = NR
        }
        next
      }
      report()
      state[1] = ""; state[3] = 0; state[4] = 0
      if (stripped ~ /^[A-Za-z]+:[ \t]*\|[ \t]*$/ && stripped !~ /^#/) {
        state[1] = stripped; sub(/:.*/, "", state[1]); state[2] = indent
      }
    }
    END { report(); exit bad }
  ' "$f" || status=1
done
exit "$status"
