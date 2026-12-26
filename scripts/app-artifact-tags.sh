#!/usr/bin/env bash
# Usage:
#   bash scripts/app-artifact-tags.sh scan [<app>…]
#   GH_TOKEN=<PAT> bash scripts/app-artifact-tags.sh delete <app> <tag>… [--yes]
#   GH_TOKEN=<PAT> bash scripts/app-artifact-tags.sh delete-package <app> [--yes]
#
# Published app artifacts (oci://ghcr.io/<owner>/marketplace/apps/<app>) outlive
# the tree that produced them: an older version tag keeps whatever wiring its
# commit had (#458 — older tags still carry Reflector).
#
# scan  pulls every installable version tag of each app (all tags but latest,
#       pr-* and sha256-*), unpacks the artifact's single layer and reports the
#       tags whose files still mention Reflector (`emberstack`). Anonymous and
#       read-only. No apps given = every apps/<app>/ with a metadata.yaml.
#       Exit 0 = clean, 1 = wiring found, 2 = error. A tag that cannot be
#       fetched is an error, never "clean".
#
# delete / delete-package  remove version tags, or a whole package, through the
#       GitHub Packages API and (delete) re-run the scan. Needs a classic PAT in
#       GH_TOKEN with read:org, read:packages and delete:packages, whose user
#       administers the package (the default workflow token cannot delete).
#       Default is a dry run; --yes deletes. A version is one digest: deleting
#       it removes every tag on it, so a requested tag that shares its digest
#       with any tag outside the list other than pr-*/sha256-* (latest, the
#       catalog's current version, …) is refused unless that tag is listed too.
#
# Needs curl, jq and tar.
set -uo pipefail
cd "$(dirname "$0")/.."

GHCR_HOST="${GHCR_HOST:-https://ghcr.io}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
OWNER="${GHCR_OWNER:-librepod}"
PREFIX="marketplace/apps"
ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
# The registry and the REST API both paginate with a Link header.
next_page() { sed -nE 's/^[Ll]ink: *<([^>]+)>; *rel="next".*/\1/p' "$1"; }
url() { case "$1" in http*) printf '%s' "$1" ;; *) printf '%s%s' "$GHCR_HOST" "$1" ;; esac; }
installable() { case "$1" in latest|pr-*|sha256-*) return 1 ;; *) return 0 ;; esac; }
disposable() { case "$1" in pr-*|sha256-*) return 0 ;; *) return 1 ;; esac; }   # may vanish with a deleted digest

# --- registry (read-only) ----------------------------------------------------
registry_get() { # <token> <path> <out-file> [curl args…] — 1 on 404, dies on other failures (-L: blobs redirect to a CDN)
  local code
  code=$(curl -sSL -o "$3" -w '%{http_code}' -H "Authorization: Bearer $1" "${@:4}" "$(url "$2")") \
    || die "registry unreachable: $2"
  case "$code" in 2*) return 0 ;; 404) return 1 ;; *) die "registry returned $code for $2" ;; esac
}
registry_tags() { # <repo> <token> — one tag per line (page bodies land in their own file: callers redirect stdout)
  local path="/v2/$1/tags/list?n=1000"
  while [ -n "$path" ]; do
    registry_get "$2" "$path" "$TMP/page" -D "$TMP/headers" || return 1
    jq -r '.tags[]?' "$TMP/page"
    path=$(next_page "$TMP/headers")
  done
}
has_reflector() { # <repo> <token> <tag> — 0 = the artifact carries Reflector wiring
  local repo="$1" tok="$2" ref="$3" inner layer
  registry_get "$tok" "/v2/$repo/manifests/$ref" "$TMP/manifest" -H "Accept: $ACCEPT" || die "no manifest $repo:$ref"
  if jq -e '.manifests' "$TMP/manifest" >/dev/null; then # an index: its first non-attestation entry is the artifact
    inner=$(jq -r '[.manifests[] | select(.platform.os != "unknown")][0].digest // .manifests[0].digest' "$TMP/manifest")
    registry_get "$tok" "/v2/$repo/manifests/$inner" "$TMP/manifest" -H "Accept: $ACCEPT" \
      || die "index entry missing for $repo:$ref"
  fi
  layer=$(jq -r '.layers[0].digest // empty' "$TMP/manifest")
  [ -n "$layer" ] || die "no layer in $repo:$ref"
  registry_get "$tok" "/v2/$repo/blobs/$layer" "$TMP/layer" || die "layer $layer missing for $repo:$ref"
  tar -xzf "$TMP/layer" -O > "$TMP/content" 2>/dev/null || die "cannot unpack layer $layer of $repo:$ref"
  grep -aq emberstack "$TMP/content"
}
scan_app() { # <app> — prints one verdict line; 0 = clean, 1 = wiring found, 2 = error
  local app="$1" repo="$OWNER/$PREFIX/$1" tok t clean=0 dirty=()
  tok=$(curl -fsS "$GHCR_HOST/token?scope=repository:$repo:pull" | jq -r .token) \
    || { echo "$app: ERROR: no pull token" >&2; return 2; }
  registry_tags "$repo" "$tok" > "$TMP/tags" || { echo "$app: ERROR: package not found" >&2; return 2; }
  while IFS= read -r t; do
    installable "$t" || continue
    if has_reflector "$repo" "$tok" "$t"; then dirty+=("$t"); else clean=$((clean + 1)); fi
  done < "$TMP/tags"
  if [ "${#dirty[@]}" -eq 0 ]; then
    echo "$app: clean ($clean version tags scanned)"; return 0
  fi
  echo "$app: REFLECTOR WIRING in ${dirty[*]} ($clean clean)"; return 1
}
scan() { # <app>… — 0 clean, 1 wiring found, 2 error
  local app rc=0 r
  for app in "$@"; do scan_app "$app"; r=$?; [ "$r" -eq 0 ] || [ "$rc" -eq 2 ] || rc=$r; done
  return "$rc"
}

# --- GitHub Packages API (write) ---------------------------------------------
api() { # <method> <path> [curl args…] — path relative to /orgs/<owner>/packages/container/
  curl -sS -X "$1" -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "${@:3}" "$GITHUB_API/orgs/$OWNER/packages/container/$2"
}
# Writes $TMP/versions rather than echoing: `die` inside a $(…) would exit only
# the subshell and let a failed API call continue as an empty version list.
api_versions() { # <encoded package>
  local out='[]' base="/orgs/$OWNER/packages/container/" path="$1/versions?per_page=100"
  while [ -n "$path" ]; do
    api GET "$path" -D "$TMP/headers" -o "$TMP/body" || die "GitHub API unreachable"
    jq -e 'type == "array"' "$TMP/body" >/dev/null \
      || die "GitHub API: $(jq -r '.message // "unexpected response"' "$TMP/body" 2>/dev/null) (token scopes: read:org, read:packages, delete:packages)"
    out=$(jq -sc '.[0] + .[1]' <<<"$out" "$TMP/body")
    path=$(next_page "$TMP/headers"); path="${path#"$GITHUB_API$base"}"
  done
  printf '%s' "$out" > "$TMP/versions"
}
tags_of() { jq -r --argjson id "$1" '.[] | select(.id == $id) | .metadata.container.tags[]' <<<"$VERS"; }
parse_delete_args() { # <app> [tags…] [--yes] → APP, YES, TAGS
  APP="$1"; YES=0; TAGS=(); shift
  for a in "$@"; do [ "$a" = "--yes" ] && YES=1 || TAGS+=("$a"); done
  ENC="${PREFIX}/$APP"; ENC="${ENC//\//%2F}"   # the API package name: marketplace%2Fapps%2F<app>
}
delete_tags() { # <app> <tag>… [--yes]
  local t id siblings s problem r rc=0 ids=()
  parse_delete_args "$@"
  [ "${#TAGS[@]}" -gt 0 ] || usage
  api_versions "$ENC"; VERS=$(cat "$TMP/versions")
  for t in "${TAGS[@]}"; do
    id=$(jq -r --arg t "$t" '.[] | select(.metadata.container.tags | index($t)) | .id' <<<"$VERS" | head -1)
    [ -n "$id" ] || { echo "$APP: tag $t is not in the registry (already deleted?)"; continue; }
    siblings=$(tags_of "$id" | grep -vx "$t" || true)
    problem=""
    for s in $siblings; do
      disposable "$s" && continue            # pr-*/sha256-* ride along with the digest
      printf '%s\n' "${TAGS[@]}" | grep -qx "$s" && continue
      problem="$problem $s"
    done
    if [ -n "$problem" ]; then
      echo "REFUSED: $APP:$t shares its digest with:$problem — deleting it removes those tags too. List them as well if that is intended." >&2
      rc=1; continue
    fi
    printf '%s\n' "${ids[@]}" | grep -qx "$id" && continue   # another listed tag on the same digest
    ids+=("$id")
    [ -z "$siblings" ] || echo "note: $APP:$t also takes its same-digest tags: $(echo $siblings)"
  done
  [ "${#ids[@]}" -gt 0 ] || return "$rc"
  if [ "$YES" -ne 1 ]; then
    echo "dry run: would delete $APP version(s) ${ids[*]} — pass --yes to delete"; return "$rc"
  fi
  for id in "${ids[@]}"; do
    code=$(api DELETE "$ENC/versions/$id" -o "$TMP/body" -w '%{http_code}')
    [ "$code" = 204 ] || die "DELETE version $id -> $code: $(jq -r '.message // empty' "$TMP/body" 2>/dev/null)"
    echo "deleted $APP version $id ($(tags_of "$id" | tr '\n' ' '))"
  done
  echo "--- re-scan ---"
  scan_app "$APP"; r=$?; [ "$r" -eq 0 ] || [ "$rc" -eq 1 ] || rc=$r
  return "$rc"
}
delete_package() { # <app> [--yes]
  local code
  parse_delete_args "$@"
  api_versions "$ENC"; VERS=$(cat "$TMP/versions")
  echo "$APP: package with $(jq length <<<"$VERS") version(s): $(jq -r '[.[].metadata.container.tags[]?] | unique | join(" ")' <<<"$VERS")"
  if [ "$YES" -ne 1 ]; then echo "dry run: would delete the whole package — pass --yes to delete"; return 0; fi
  code=$(api DELETE "$ENC" -o "$TMP/body" -w '%{http_code}')
  [ "$code" = 204 ] || die "DELETE package -> $code: $(jq -r '.message // empty' "$TMP/body" 2>/dev/null) (needs delete:packages and package-admin rights)"
  echo "deleted package $PREFIX/$APP"
}

[ "$#" -gt 0 ] || set -- scan
CMD="$1"; shift
case "$CMD" in
  scan)
    [ "$#" -gt 0 ] || set -- $(for m in apps/*/metadata.yaml; do basename "$(dirname "$m")"; done)
    scan "$@"
    ;;
  delete | delete-package)
    [ -n "${GH_TOKEN:-}" ] || { echo "ERROR: GH_TOKEN with read:org, read:packages, delete:packages is required" >&2; exit 2; }
    [ "$#" -ge 1 ] || usage
    if [ "$CMD" = delete ]; then delete_tags "$@"; else delete_package "$@"; fi
    ;;
  *) usage ;;
esac
