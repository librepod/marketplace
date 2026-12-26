#!/usr/bin/env bash
# Test harness for scripts/check-reflector-retired.sh. Run from the repo root:
#   bash scripts/test-check-reflector-retired.sh
# Needs only bash, grep, find and awk.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

# Fresh fixture tree: the script under test and a tree that satisfies all three
# rules — Secret-form CA mounts, a history comment naming the annotation, a
# semver-range app — so each case adds exactly one offence.
new_tree() {
  T="$TMP/tree"; rm -rf "$T"
  mkdir -p "$T/scripts" "$T/apps/clean/base" "$T/apps/range" "$T/infrastructure/x"
  cp "$REPO_ROOT/scripts/check-reflector-retired.sh" "$T/scripts/"
  mkmeta() { # <app> <ref line> [more lines inside the source template...]
    local app="$1" ref="$2"; shift 2
    mkdir -p "$T/apps/$app"
    { printf 'spec:\n  source:\n    url: "oci://example/apps/%s"\n  templates:\n    source: |\n      spec:\n        ref:\n' "$app"
      [ $# -eq 0 ] || printf '          %s\n' "$@"
      printf '          %s\n    release: |\n      kind: Kustomization\n' "$ref"; } > "$T/apps/$app/metadata.yaml"
  }
  mkmeta clean 'tag: "__VERSION__"'
  mkmeta range 'semver: "^__VERSION__"'
  cat > "$T/apps/clean/base/deployment.yaml" <<'EOF'
# Reflector used to fill step-certificates-certs
# (reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true") — retired.
spec:
  template:
    spec:
      volumes:
        - name: root-ca
          secret:
            secretName: step-certificates-certs
      initContainers:
        - name: merge-ca-bundle
          volumeMounts:
            - name: root-ca
              mountPath: /mnt/root-ca
EOF
  cat > "$T/apps/clean/base/values.yaml" <<'EOF'
persistence:
  root-ca-cert:
    type: secret
    existingSecret: step-certificates-certs
EOF
  cat > "$T/infrastructure/x/externalsecret.yaml" <<'EOF'
# Replaces the Reflector auto-mirror of step-certificates-certs.
kind: ExternalSecret
EOF
}

run() { ( cd "$T" && bash scripts/check-reflector-retired.sh ) >"$TMP/out" 2>"$TMP/err" && RC=0 || RC=$?; }
expect_pass() { # <label>
  local label="$1"; run
  [ "$RC" -eq 0 ] || fail "$label: expected exit 0, got $RC ($(cat "$TMP/err"))"
  grep -q '^OK' "$TMP/out" || fail "$label: no OK: $(cat "$TMP/out" "$TMP/err")"
}
expect_fail() { # <label> <file> <line> <stderr pattern>
  local label="$1" file="$2" line="$3" pat="$4"; run
  [ "$RC" -eq 1 ] || fail "$label: expected exit 1, got $RC"
  grep -q "^::error file=$file,line=$line::" "$TMP/err" || fail "$label: no annotation for $file:$line: $(cat "$TMP/err")"
  grep -q -- "$pat" "$TMP/err" || fail "$label: stderr lacks '$pat': $(cat "$TMP/err")"
  [ ! -s "$TMP/out" ] || fail "$label: OK printed on a failing tree"
}

clean_tree_passes() {
  new_tree
  expect_pass clean
  ( cd "$T/scripts" && bash check-reflector-retired.sh ) >"$TMP/out" 2>&1 || fail "from_subdir: exit $? ($(cat "$TMP/out"))"
  grep -q '^OK' "$TMP/out" || fail "from_subdir: no OK: $(cat "$TMP/out")"
}
annotation_fails() {
  new_tree
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  annotations:\n    reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"\n' > "$T/apps/clean/base/stub.yaml"
  expect_fail annotation apps/clean/base/stub.yaml 5 "Reflector wiring is retired"
}
reflection_auto_key_fails_under_infrastructure() {
  new_tree
  printf 'metadata:\n  annotations:\n    reflection-auto: "true"\n' > "$T/infrastructure/x/other.yaml"
  expect_fail infra infrastructure/x/other.yaml 3 "Reflector wiring is retired"
}
configmap_block_fails() {
  new_tree
  cat > "$T/apps/clean/base/cm-mount.yaml" <<'EOF'
spec:
  template:
    spec:
      volumes:
        - name: root-ca
          configMap:
            name: step-certificates-certs
EOF
  expect_fail cm_block apps/clean/base/cm-mount.yaml 7 "not a ConfigMap"
}
existing_configmap_inline_fails() {
  new_tree
  printf 'persistence:\n  root-ca:\n    existingConfigMap: step-certificates-certs\n' > "$T/apps/clean/base/inline.yaml"
  expect_fail inline apps/clean/base/inline.yaml 3 "not a ConfigMap"
}
configmap_of_another_object_passes() {  # only the retired CA object is guarded
  new_tree
  printf 'volumes:\n  - configMap:\n      name: gatus-config\n    configMap:\n      name: other\n' > "$T/apps/clean/base/other.yaml"
  expect_pass other_cm
}
dedent_ends_the_mapping() {  # a sibling key at the configMap: indent is not inside it
  new_tree
  cat > "$T/apps/clean/base/dedent.yaml" <<'EOF'
values:
  persistence:
    root-ca:
      configMap:
        name: other
      secretName: step-certificates-certs
EOF
  expect_pass dedent
}
hardcoded_tag_fails() {
  new_tree; mkmeta clean 'tag: "v5.36.0"'
  expect_fail tag apps/clean/metadata.yaml 8 'pins artifact ref "v5.36.0"'
}
semver_without_sentinel_fails() {
  new_tree; mkmeta range 'semver: "^1.0.0"'
  expect_fail semver apps/range/metadata.yaml 8 'pins artifact ref "\^1.0.0"'
}
template_comment_prose_passes() {  # the canonical template comment names other spellings; comments are not refs
  new_tree; mkmeta clean 'tag: "__VERSION__"   # sentinel: catalog generation fills it from spec.version' \
    '# Any other spelling (e.g. "<version>" or tag: latest) leaks through.'
  expect_pass comment
}
reports_every_offence() {
  new_tree; mkmeta clean 'tag: "v5.36.0"'
  printf 'reflection-auto: "true"\n' > "$T/infrastructure/x/other.yaml"
  run
  [ "$RC" -eq 1 ] || fail "all_offences: expected exit 1, got $RC"
  [ "$(grep -c '^::error ' "$TMP/err")" -eq 2 ] || fail "all_offences: expected 2 annotations: $(cat "$TMP/err")"
}

for t in clean_tree_passes annotation_fails reflection_auto_key_fails_under_infrastructure \
         configmap_block_fails existing_configmap_inline_fails configmap_of_another_object_passes \
         dedent_ends_the_mapping hardcoded_tag_fails semver_without_sentinel_fails \
         template_comment_prose_passes reports_every_offence; do
  "$t"; echo "ok $t"
done
echo PASS
