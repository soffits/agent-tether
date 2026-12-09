#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

if [ "${TETHER_LIVE_TEST:-}" != 1 ]; then
	echo "SKIP test-tether-live (set TETHER_LIVE_TEST=1: starts a local tailcat server and needs the public relays)"
	exit 0
fi
command -v tailcat >/dev/null 2>&1 || { echo "FAIL: tailcat not found"; exit 1; }

here=$(cd "$(dirname "$0")/.." && pwd)
tether=$here/scripts/tether
tmp=$(mktemp -d)
server=""
cleanup() {
	"$tether" stop m1 >/dev/null 2>&1 || true
	if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
	rm -rf "$tmp"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
export TETHER_DIR=$tmp/targets TETHER_MUX_IDLE=4

clients() { pgrep -x tailcat -a | grep -c -- "--key=$TETHER_DIR/m1/" || true; }

nodekey=$("$tether" keygen m1 | sed -n 's/^NODEKEY=//p')
pub=$(cut -d' ' -f1-2 <"$TETHER_DIR/m1/id_ed25519.pub")
tailcat serve --key=new --allow="$nodekey" --ssh-authorized-keys="$pub agent-tether" ssh >"$tmp/server.log" 2>&1 &
server=$!
for _ in $(seq 1 30); do
	addr=$(grep -o 'tc[A-Za-z0-9_-]\{40,\}' "$tmp/server.log" | head -1 || true)
	[ -n "$addr" ] && break
	sleep 1
done
[ -n "${addr:-}" ] || fail "the local server printed no address: $(cat "$tmp/server.log")"
"$tether" set-address m1 "$addr" >/dev/null

out=$(timeout 60 "$tether" ssh m1 'echo first' 2>&1) || fail "first call: $out"
[ "$out" = first ] || fail "first call printed: $out"
[ "$(clients)" = 1 ] || fail "expected one tailcat client, found $(clients)"

out=$(timeout 60 "$tether" spawn m1 --log "$tmp/job.log" -- sleep 60 2>&1) || fail "spawn: $out"
case "$out" in "spawned pid "*) ;; *) fail "spawn printed: $out" ;; esac
job=${out##* }
sleep 3
[ "$(ps -o sid= -p "$job" | tr -d ' ')" = "$job" ] || fail "the spawned job did not survive its call in its own session"
kill "$job"

"$tether" ssh m1 'sleep 8; echo long' >"$tmp/long.out" 2>&1 &
long=$!
sleep 1
start=$SECONDS
pids=()
for i in 1 2 3 4 5; do
	timeout 30 "$tether" ssh m1 "echo short$i" >"$tmp/short.$i" 2>&1 &
	pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || fail "a short call failed while a long one ran"; done
[ $((SECONDS - start)) -lt 6 ] || fail "short calls waited for the long one"
for i in 1 2 3 4 5; do [ "$(cat "$tmp/short.$i")" = "short$i" ] || fail "short call $i printed: $(cat "$tmp/short.$i")"; done
[ "$(clients)" = 1 ] || fail "parallel calls opened $(clients) tailcat clients"
wait "$long"
[ "$(cat "$tmp/long.out")" = long ] || fail "long call printed: $(cat "$tmp/long.out")"

sleep 7
[ ! -e "$TETHER_DIR/m1/mux/s" ] || fail "the shared connection outlived its idle time"
[ "$(clients)" = 0 ] || fail "a tailcat client outlived the shared connection"

timeout 60 "$tether" ssh m1 'echo again' >/dev/null || fail "call after idle expiry"
master=$(pgrep -f "^ssh .*ControlMaster=yes.*$TETHER_DIR/m1" | head -1)
[ -n "$master" ] || fail "no master process"
kill -9 "$master"
sleep 3
[ "$(clients)" = 0 ] || fail "a tailcat client outlived a killed master"
[ "$(timeout 60 "$tether" ssh m1 'echo recovered' 2>&1)" = recovered ] || fail "call after a killed master"

echo "PASS test-tether-live"
