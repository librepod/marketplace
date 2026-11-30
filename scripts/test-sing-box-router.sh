#!/usr/bin/env bash
# Test harness for router-init, the init container components/sing-box-router
# adds to the app. Run from the repo root on Linux with unprivileged user
# namespaces (needs yq v4, ip, unshare and iptables):
#   nix-shell shell.nix --run 'bash scripts/test-sing-box-router.sh'
# Runs the command twice in one throwaway network namespace, which is what a
# kubelet retry of the container sees, and compares the rules left behind with
# the set verified against real VPN traffic on a live cluster: the first rule
# (iif lo) is what keeps the traffic TPROXY hands to sing-box from being
# dropped as a spoofed source while the app has src_valid_mark switched on.
# The script alone is covered here, not what the rules do to traffic.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

yq '.spec.template.spec.initContainers[] | select(.name == "router-init") | .command[2]' \
  components/sing-box-router/patch-deployment.yaml > "$TMP/router-init.sh"
# Both iptables flavours are read: which one the script picks is the kernel's choice.
rules='ip rule show | grep "0x1/0x1"; ip route show table 100
  for i in iptables-legacy iptables-nft; do $i -t mangle -S PREROUTING 2>/dev/null | grep TPROXY; done'
rc=0
OUT=$(unshare --user --map-root-user --net sh -c "
  sh '$TMP/router-init.sh' >/dev/null || exit 90
  $rules; echo ===
  sh '$TMP/router-init.sh' >/dev/null || exit 91
  $rules" 2>"$TMP/err") || rc=$?
[ "$rc" -ne 90 ] || fail "the first run failed on an empty namespace: $(cat "$TMP/err")"
[ "$rc" -ne 91 ] || fail "the second run failed, so a guard disagrees with its own add: $(cat "$TMP/err")"
[ "$rc" -eq 0 ] || fail "cannot run in a network namespace (exit $rc): $(cat "$TMP/err")"

EXPECTED='32764: from all fwmark 0x1/0x1 iif lo lookup main
32765: from all fwmark 0x1/0x1 lookup 100
local default dev lo scope host
-A PREROUTING -i wg0 -p tcp -j TPROXY --on-port 12345 --tproxy-mark 0x1/0x1
-A PREROUTING -i wg0 -p udp -j TPROXY --on-port 12345 --tproxy-mark 0x1/0x1'
# Blank lines, stray spaces and the default on-ip 0.0.0.0, which not every iptables prints, are dropped.
for run in 1 2; do
  got=$(printf '%s\n' "${OUT%%===*}" | tr -s ' \t' ' ' | sed -e 's/^ //' -e 's/ $//' -e '/^$/d' -e 's/ --on-ip 0\.0\.0\.0//')
  [ "$got" = "$EXPECTED" ] || fail "run $run left unexpected rules:
$OUT"
  OUT=${OUT#*===}
done
echo OK
