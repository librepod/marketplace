#!/usr/bin/env bash
# Test harness for scripts/app-artifact-tags.sh. Run from the repo root:
#   nix-shell shell.nix --run 'bash scripts/test-app-artifact-tags.sh'
# Needs node, curl, jq and tar. Nothing touches the real registry or API: a
# throwaway node server stands in for both (GHCR_HOST / GITHUB_API are the
# script's endpoints).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }
command -v node >/dev/null || fail "node is required (nix-shell shell.nix provides it)"

# Two real artifact layers: the clean one carries the ESO wiring, the other the
# retired Reflector annotation.
mkdir -p "$TMP/layer-clean/overlays/librepod" "$TMP/layer-dirty/base"
printf 'kind: ExternalSecret\n' > "$TMP/layer-clean/overlays/librepod/externalsecret-ca.yaml"
printf '  reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"\n' > "$TMP/layer-dirty/base/cm.yaml"
tar -czf "$TMP/clean.tgz" -C "$TMP/layer-clean" . && tar -czf "$TMP/dirty.tgz" -C "$TMP/layer-dirty" .
CLEAN="sha256:$(sha256sum "$TMP/clean.tgz" | cut -d' ' -f1)"
DIRTY="sha256:$(sha256sum "$TMP/dirty.tgz" | cut -d' ' -f1)"
cp "$TMP/clean.tgz" "$TMP/$CLEAN" && cp "$TMP/dirty.tgz" "$TMP/$DIRTY"

# Fake GHCR + Packages API. Tags per package (paginated: 3 per page), the
# manifest behind each tag, and the version list the API serves and shrinks.
# apps/demo: v5.34.0 clean; v5.36.0 dirty behind an index; next-1 dirty.
# apps/broke: one tag whose layer is missing.
STATE="$TMP" CLEAN="$CLEAN" DIRTY="$DIRTY" node >"$TMP/server.log" 2>&1 <<'NODE' &
const http = require('http'), fs = require('fs'), path = require('path');
const dir = process.env.STATE;
const manifest = d => JSON.stringify({ layers: [{ digest: d }] });
const packages = {
  'apps/demo': {
    tags: ['latest', 'pr-9', 'sha256-aaa', 'v5.34.0', 'v5.36.0', 'sha256-bbb', 'next-1'],
    manifests: {
      v5: manifest(process.env.CLEAN),
      'sha256-aaa': 'v5', latest: 'v5',
      v534: manifest(process.env.CLEAN), 'v5.34.0': 'v534',
      idx: JSON.stringify({ manifests: [{ digest: 'sha256-inner' }] }),
      'v5.36.0': 'idx', 'sha256-inner': manifest(process.env.DIRTY),
      'next-1': manifest(process.env.DIRTY), 'sha256-bbb': 'next-1',
    },
    versions: [
      { id: 1, metadata: { container: { tags: ['latest', 'sha256-aaa'] } } },
      { id: 2, metadata: { container: { tags: ['v5.34.0'] } } },
      { id: 3, metadata: { container: { tags: ['v5.36.0', 'pr-9', 'sha256-bbb'] } } },
      { id: 4, metadata: { container: { tags: ['next-1', 'v0.9.0'] } } },
    ],
  },
  'apps/solo': { tags: ['1.0.0'], manifests: { '1.0.0': manifest(process.env.CLEAN) }, versions: [{ id: 9, metadata: { container: { tags: ['1.0.0'] } } }] },
  'apps/broke': { tags: ['0.1.0'], manifests: { '0.1.0': manifest('sha256:missing') }, versions: [] },
  'apps/late': { tags: ['latest', '0.1.0'], manifests: { latest: manifest(process.env.DIRTY), '0.1.0': 'latest' },
                 versions: [{ id: 7, metadata: { container: { tags: ['latest', '0.1.0'] } } }] },
};
const log = m => fs.appendFileSync(path.join(dir, 'requests.log'), m + '\n');
http.createServer((req, res) => {
  const u = new URL(req.url, 'http://x');
  const send = (code, body, headers = {}) => { res.writeHead(code, headers); res.end(body); };
  let m;
  log(`${req.method} ${u.pathname}${u.search}`);
  if (u.pathname === '/token') return send(200, '{"token":"anon"}');
  const pkg = packages[(u.pathname.match(/\/(apps\/[^/]+)\//) || [])[1]];
  if (u.pathname.includes('/apps/') && !pkg) return send(404, '{}');   // no such package
  if ((m = u.pathname.match(/^\/v2\/[^/]+\/[^/]+\/(apps\/[^/]+)\/tags\/list$/))) {   // 2 pages: Link header then the rest
    const tags = packages[m[1]].tags, page = u.searchParams.get('page') ? tags.slice(3) : tags.slice(0, 3);
    const next = u.searchParams.get('page') ? {} : { Link: `<http://${req.headers.host}${u.pathname}?page=2>; rel="next"` };
    return send(200, JSON.stringify({ tags: page }), next);
  }
  if ((m = u.pathname.match(/^\/v2\/[^/]+\/[^/]+\/(apps\/[^/]+)\/manifests\/(.+)$/))) {
    const v = packages[m[1]].manifests[m[2]];
    return v ? send(200, packages[m[1]].manifests[v] || v) : send(404, '{}');
  }
  if ((m = u.pathname.match(/^\/v2\/[^/]+\/[^/]+\/(apps\/[^/]+)\/blobs\/(.+)$/))) {
    const f = path.join(dir, m[2]);
    if (!fs.existsSync(f)) return send(307, '', { Location: `/blob/${m[2]}` }); // the real registry redirects to a CDN
    return send(200, fs.readFileSync(f));
  }
  if (u.pathname.startsWith('/blob/')) return send(404, '{}');
  if (u.pathname.startsWith('/orgs/') && !/vnd\.github\+json/.test(req.headers.accept || ''))
    return send(415, '{"message":"Unsupported Media Type"}');   // the Packages API media type is required here
  if ((m = u.pathname.match(/^\/orgs\/[^/]+\/packages\/container\/([^/]+)\/versions$/))) {
    const p = packages[decodeURIComponent(m[1]).replace(/^marketplace\//, '')];
    return p ? send(200, JSON.stringify(p.versions)) : send(404, '{"message":"Not Found"}');
  }
  if ((m = u.pathname.match(/^\/orgs\/[^/]+\/packages\/container\/([^/]+)\/versions\/(\d+)$/)) && req.method === 'DELETE') {
    const p = packages[decodeURIComponent(m[1]).replace(/^marketplace\//, '')], gone = p.versions.find(v => v.id === +m[2]);
    p.versions = p.versions.filter(v => v !== gone);
    p.tags = p.tags.filter(t => !gone.metadata.container.tags.includes(t));   // the registry drops the version's tags
    return send(204, '');
  }
  if ((m = u.pathname.match(/^\/orgs\/[^/]+\/packages\/container\/([^/]+)$/)) && req.method === 'DELETE') {
    packages[decodeURIComponent(m[1]).replace(/^marketplace\//, '')].versions = []; return send(204, '');
  }
  send(404, '{"message":"Not Found"}');
}).listen(0, '127.0.0.1', function () { fs.writeFileSync(path.join(dir, 'port'), String(this.address().port)); });
NODE
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP/port" ] && break; sleep 0.2; done
[ -s "$TMP/port" ] || fail "fake registry did not start: $(cat "$TMP/server.log")"
PORT=$(cat "$TMP/port")
export GHCR_HOST="http://127.0.0.1:$PORT" GITHUB_API="http://127.0.0.1:$PORT"
SCRIPT="$REPO_ROOT/scripts/app-artifact-tags.sh"

run() { : > "$TMP/requests.log"; bash "$SCRIPT" "$@" >"$TMP/out" 2>"$TMP/err" && RC=0 || RC=$?; }
expect_out() { grep -q -- "$1" "$TMP/out" || fail "$2: stdout lacks '$1': $(cat "$TMP/out" "$TMP/err")"; }
expect_err() { grep -q -- "$1" "$TMP/err" || fail "$2: stderr lacks '$1': $(cat "$TMP/out" "$TMP/err")"; }
expect_rc() { [ "$RC" -eq "$1" ] || fail "$2: expected exit $1, got $RC ($(cat "$TMP/out" "$TMP/err"))"; }

scan_reports_dirty_tags_only() {  # latest/pr-*/sha256-* are never fetched; an index is descended; Link is followed
  run scan demo solo
  expect_rc 1 "$FUNCNAME"
  expect_out '^demo: REFLECTOR WIRING in v5.36.0 next-1 (1 clean)$' "$FUNCNAME"
  expect_out '^solo: clean (1 version tags scanned)$' "$FUNCNAME"
  [ "$(grep -cE 'manifests/(sha256-aaa|pr-9|latest)$' "$TMP/requests.log")" -eq 0 ] || fail "$FUNCNAME: fetched a non-version tag"
  grep -q 'tags/list?page=2' "$TMP/requests.log" || fail "$FUNCNAME: did not follow the Link header"
}
scan_of_a_clean_package_passes() { run scan solo; expect_rc 0 "$FUNCNAME"; }
unfetchable_tag_is_an_error_never_clean() {  # a manifest whose layer does not exist
  run scan broke
  expect_rc 2 "$FUNCNAME"; expect_err 'ERROR: layer sha256:missing missing' "$FUNCNAME"
  ! grep -q ': clean' "$TMP/out" || fail "$FUNCNAME: reported clean"
}
missing_package_is_an_error() { run scan nope; expect_rc 2 "$FUNCNAME"; expect_err 'nope: ERROR: package not found' "$FUNCNAME"; }
delete_without_token_fails() { GH_TOKEN= run delete demo v5.36.0; expect_rc 2 "$FUNCNAME"; expect_err 'GH_TOKEN .* is required' "$FUNCNAME"; }

export GH_TOKEN=fake   # the API routes accept any token; the real one needs read:org, read:packages, delete:packages
api_failure_aborts_delete() {  # a failed version listing must not read as "nothing to delete"
  run delete nope 1.0.0
  expect_rc 2 "$FUNCNAME"; expect_err 'ERROR: GitHub API: Not Found' "$FUNCNAME"
  ! grep -q 'not in the registry\|dry run' "$TMP/out" || fail "$FUNCNAME: carried on after the API error: $(cat "$TMP/out")"
}
delete_is_a_dry_run_by_default() {
  run delete demo v5.36.0; expect_rc 0 "$FUNCNAME"
  expect_out '^dry run: would delete demo version(s) 3' "$FUNCNAME"
  expect_out 'also takes its same-digest tags: pr-9 sha256-bbb' "$FUNCNAME"
  ! grep -q '^DELETE' "$TMP/requests.log" || fail "$FUNCNAME: deleted without --yes"
}
delete_refuses_a_tag_sharing_its_digest_with_an_installable_tag() {
  run delete demo next-1; expect_rc 1 "$FUNCNAME"
  expect_err 'REFUSED: demo:next-1 shares its digest with: v0.9.0' "$FUNCNAME"
  ! grep -q '^DELETE' "$TMP/requests.log" || fail "$FUNCNAME: deleted a refused tag"
}
delete_refuses_a_tag_sharing_its_digest_with_latest_even_with_yes() {
  run delete late 0.1.0 --yes
  expect_rc 1 "$FUNCNAME"; expect_err 'REFUSED: late:0.1.0 shares its digest with: latest' "$FUNCNAME"
  ! grep -q '^DELETE' "$TMP/requests.log" || fail "$FUNCNAME: deleted a refused tag"
}
delete_removes_the_digest_then_rescans() {
  run delete demo v5.36.0 next-1 v0.9.0 --yes; expect_rc 0 "$FUNCNAME"
  [ "$(grep -c '^DELETE ' "$TMP/requests.log")" -eq 2 ] || fail "$FUNCNAME: expected 2 DELETEs: $(cat "$TMP/requests.log")"
  expect_out '^demo: clean (1 version tags scanned)$' "$FUNCNAME"
}
delete_package_removes_everything() {
  run delete-package solo; expect_rc 0 "$FUNCNAME"; expect_out 'dry run' "$FUNCNAME"
  run delete-package solo --yes; expect_rc 0 "$FUNCNAME"
  expect_out '^solo: package with 1 version(s): 1.0.0$' "$FUNCNAME"; expect_out '^deleted package marketplace/apps/solo$' "$FUNCNAME"
  grep -q '^DELETE /orgs/librepod/packages/container/marketplace%2Fapps%2Fsolo$' "$TMP/requests.log" || fail "$FUNCNAME: wrong package path: $(cat "$TMP/requests.log")"
}

for t in scan_reports_dirty_tags_only scan_of_a_clean_package_passes unfetchable_tag_is_an_error_never_clean \
         missing_package_is_an_error delete_without_token_fails api_failure_aborts_delete delete_is_a_dry_run_by_default \
         delete_refuses_a_tag_sharing_its_digest_with_an_installable_tag \
         delete_refuses_a_tag_sharing_its_digest_with_latest_even_with_yes \
         delete_removes_the_digest_then_rescans delete_package_removes_everything; do
  "$t"; echo "ok $t"
done
echo PASS
