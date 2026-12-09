#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
tether=$here/scripts/tether
tmp=$(mktemp -d)
cleanup() {
	if [ -s "$tmp/pids" ]; then xargs kill <"$tmp/pids" 2>/dev/null || true; fi
	rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$tmp/bin"
log=$tmp/calls.log
fail() { echo "FAIL: $*"; exit 1; }

command -v flock >/dev/null 2>&1 || { echo "SKIP test-tether-mux (needs flock)"; exit 0; }
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "SKIP test-tether-mux (needs bash 4)"; exit 0; }

cat >"$tmp/bin/tailcat" <<EOF
#!/bin/bash
echo "tailcat \$*" >> "$log"
case "\$*" in
genkey*) k=\${3#--key=}; echo key > "\$k" ;;
*printpub) printf 'nodekey:%064d\n' "\$(printf '%s' "\$1" | cksum | cut -d' ' -f1)" ;;
*" 22") echo "stub tailcat stderr" >&2; if [ -n "\${STUB_HOLD:-}" ]; then exec sleep 120; fi ;;
esac
EOF
cat >"$tmp/bin/ssh" <<EOF
#!/bin/bash
args=("\$@")
cp="" ctl="" proxy="" op="" fn=""
for ((i = 0; i < \${#args[@]}; i++)); do
	case "\${args[i]}" in
	-O) op=\${args[i + 1]} ;;
	-fN) fn=1 ;;
	-o)
		o=\${args[i + 1]}
		case "\$o" in
		ControlPath=*) [ -n "\$cp" ] || cp=\${o#ControlPath=} ;;
		ControlMaster=*) [ -n "\$ctl" ] || ctl=\${o#ControlMaster=} ;;
		ProxyCommand=*) [ -n "\$proxy" ] || proxy=\${o#ProxyCommand=} ;;
		esac
		;;
	esac
done
if [ -n "\$op" ]; then
	case "\$op" in
	check) [ -e "\$cp" ] ;;
	exit) rm -f "\$cp"; if [ -s "\$cp.tun" ]; then kill "\$(cat "\$cp.tun")" 2>/dev/null || true; fi ;;
	esac
	exit
fi
if [ "\$ctl" = yes ] && [ -n "\$fn" ]; then
	sleep 0.3
	line=master; for a in "\$@"; do line+=" [\$a]"; done; echo "\$line" >> "$log"
	if [ -e "\$cp" ]; then echo dup >> "$tmp/dup"; fi
	: > "\$cp"
	sleep 120 >/dev/null 2>&1 </dev/null &
	echo \$! >> "$tmp/pids"
	STUB_HOLD=1 sh -c "exec \$proxy" >/dev/null 2>&1 </dev/null &
	echo \$! > "\$cp.tun"
	echo \$! >> "$tmp/pids"
	sleep 0.3
	exit 0
fi
if [ -n "\$cp" ] && { [ ! -e "\$cp" ] || [ -e "$tmp/vanish" ]; }; then
	rm -f "$tmp/vanish" "\$cp"
	if [ -s "\$cp.tun" ]; then kill "\$(cat "\$cp.tun")" 2>/dev/null || true; fi
	if [ -n "\$proxy" ]; then sh -c "\$proxy" || true; fi
	echo "ssh: could not connect" >&2
	exit 255
fi
line=call; for a in "\$@"; do line+=" [\$a]"; done; echo "\$line" >> "$log"
case "\$*" in *sleep*) sleep 3 ;; esac
echo ok
EOF
cat >"$tmp/bin/scp" <<EOF
#!/bin/bash
[ \$# -eq 1 ] && exit 1
args=("\$@")
cp="" proxy=""
for ((i = 0; i < \${#args[@]}; i++)); do
	if [ "\${args[i]}" = -o ]; then
		o=\${args[i + 1]}
		case "\$o" in
		ControlPath=*) [ -n "\$cp" ] || cp=\${o#ControlPath=} ;;
		ProxyCommand=*) [ -n "\$proxy" ] || proxy=\${o#ProxyCommand=} ;;
		esac
	fi
done
if [ ! -e "\$cp" ] || [ -e "$tmp/vanish" ]; then
	rm -f "$tmp/vanish" "\$cp"
	if [ -s "\$cp.tun" ]; then kill "\$(cat "\$cp.tun")" 2>/dev/null || true; fi
	if [ -n "\$proxy" ]; then sh -c "\$proxy" || true; fi
	exit 1
fi
line=scp; for a in "\$@"; do line+=" [\$a]"; done; echo "\$line" >> "$log"
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" TETHER_DIR="$tmp/targets"
unset TETHER_MUX TETHER_MUX_IDLE

"$tether" keygen m1 >/dev/null
"$tether" set-address m1 tcEXAMPLE >/dev/null

: >"$log"
pids=()
for i in 1 2 3 4 5 6; do
	"$tether" ssh m1 "hostname $i" >"$tmp/out.$i" 2>&1 </dev/null &
	pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || fail "a parallel call failed"; done
for i in 1 2 3 4 5 6; do [ "$(cat "$tmp/out.$i")" = ok ] || fail "call $i printed: $(cat "$tmp/out.$i")"; done
[ "$(grep -c '^master' "$log")" = 1 ] || fail "parallel cold calls opened more than one master: $(grep '^master' "$log")"
[ "$(grep -c '^call' "$log")" = 6 ] || fail "not every call went through the shared connection"
[ "$(grep -c ' 22$' "$log")" = 1 ] || fail "parallel cold calls opened more than one tunnel: $(grep ' 22$' "$log")"
[ ! -e "$tmp/dup" ] || fail "a master started over a live socket"

master=$(grep '^master' "$log")
for want in "[ControlMaster=yes]" "[ControlPersist=300]" "[-fN]" "[ProxyCommand=$tether proxy $TETHER_DIR/m1 master]" \
	"[UserKnownHostsFile=$TETHER_DIR/m1/known_hosts]"; do
	grep -qF -- "$want" <<<"$master" || fail "master call lacks $want: $master"
done
call=$(grep '^call' "$log" | head -1)
for want in "[ControlMaster=no]" "[-i] [$TETHER_DIR/m1/id_ed25519]" "[target] [hostname"; do
	grep -qF -- "$want" <<<"$call" || fail "client call lacks $want: $call"
done
if grep -qF -- "ControlPersist" <<<"$call"; then fail "a client call carries ControlPersist"; fi

[ -z "$(ls "$TETHER_DIR"/m1/mux/miss.* "$TETHER_DIR"/m1/mux/wait.* 2>/dev/null || true)" ] || fail "calls left marker files behind"

start=$SECONDS
"$tether" ssh m1 'sleep 1' >/dev/null </dev/null &
long=$!
sleep 0.5
t0=$SECONDS
[ "$("$tether" ssh m1 date </dev/null)" = ok ] || fail "short call during a long one"
[ $((SECONDS - t0)) -le 1 ] || fail "a short call waited for a long one"
kill -0 "$long" 2>/dev/null || fail "the long call ended before the short one"
wait "$long"
[ $((SECONDS - start)) -ge 3 ] || fail "the long call did not run"
[ "$(grep -c '^master' "$log")" = 1 ] || fail "a second master opened for the short call"

echo busy >"$tmp/vanish"
: >"$log"
[ "$("$tether" ssh m1 date </dev/null 2>/dev/null)" = ok ] || fail "call after the master vanished"
[ "$(grep -c '^master' "$log")" = 1 ] || fail "a vanished master was not replaced exactly once: $(cat "$log")"

echo busy >"$tmp/vanish"
: >"$log"
echo data >"$tmp/f.txt"
"$tether" scp m1 "$tmp/f.txt" target:/tmp/f.txt || fail "scp after the master vanished"
[ "$(grep -c '^master' "$log")" = 1 ] || fail "scp did not reopen the master once: $(cat "$log")"
grep -q '^scp .*\[target:/tmp/f.txt\]' "$log" || fail "scp did not run after the retry: $(cat "$log")"

"$tether" ssh m1 'sleep 1' >/dev/null </dev/null &
long=$!
sleep 0.5
if out=$("$tether" ping m1 2>&1); then fail "ping ran while commands used the only key"; fi
case "$out" in *"running commands hold every client key"*) ;; *) fail "ping while busy said: $out" ;; esac
wait "$long"

: >"$log"
"$tether" ping m1 >/dev/null || fail "ping with an idle shared connection"
[ ! -e "$TETHER_DIR/m1/mux/s" ] || fail "ping left an idle shared connection open"
grep -q ' ping tcEXAMPLE$' "$log" || fail "ping did not run: $(cat "$log")"

"$tether" ssh m1 date >/dev/null </dev/null
[ -e "$TETHER_DIR/m1/mux/s" ] || fail "no shared connection to stop"
[ "$("$tether" stop m1)" = "closed the shared connection to m1" ] || fail "stop"
[ ! -e "$TETHER_DIR/m1/mux/s" ] || fail "stop left the socket"
[ "$("$tether" stop m1)" = "no shared connection to m1" ] || fail "stop without a connection"

"$tether" ssh m1 date >/dev/null </dev/null
"$tether" forget m1 >/dev/null
[ ! -e "$TETHER_DIR/m1" ] || fail "forget left the directory"

"$tether" keygen m2 >/dev/null
"$tether" set-address m2 tcOTHER >/dev/null
: >"$log"
if out=$(TETHER_MUX_IDLE=soon "$tether" ssh m2 date 2>&1 </dev/null); then fail "a bad idle time was accepted"; fi
case "$out" in *TETHER_MUX_IDLE*) ;; *) fail "bad idle time said: $out" ;; esac
[ "$(TETHER_MUX=0 "$tether" ssh m2 date </dev/null)" = ok ] || fail "ssh with sharing off"
grep -q '^call' "$log" || fail "no call with sharing off"
if grep -qE '^master|ControlPath' "$log"; then fail "sharing off still used a control socket: $(cat "$log")"; fi

: >"$log"
err=$("$tether" proxy m2 master 2>&1 >/dev/null) || fail "proxy master"
[ -z "$err" ] || fail "proxy master wrote to the caller's stderr: $err"
grep -q 'stub tailcat stderr' "$TETHER_DIR/m2/tunnel.log" || fail "proxy master did not log tailcat's stderr"

echo "PASS test-tether-mux"
