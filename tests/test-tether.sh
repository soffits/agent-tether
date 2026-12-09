#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
tether=$here/scripts/tether
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
log=$tmp/calls.log
fail() { echo "FAIL: $*"; exit 1; }

cat >"$tmp/bin/tailcat" <<EOF
#!/bin/bash
echo "tailcat \$*" >> "$log"
case "\$*" in
genkey*) k=\${3#--key=}; echo key > "\$k" ;;
*printpub) printf 'nodekey:%064d\n' "\$(printf '%s' "\$1" | cksum | cut -d' ' -f1)" ;;
*" 22" | *" forward "*) sleep 2 ;;
esac
EOF
cat >"$tmp/bin/ssh" <<EOF
#!/bin/bash
printf 'ssh' >> "$log"; printf ' [%s]' "\$@" >> "$log"; echo >> "$log"
n=\$(cat "$tmp/ssh-fails" 2>/dev/null || echo 0)
if [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$tmp/ssh-fails"; exit 255; fi
cat > "$tmp/ssh-stdin"
echo ok
EOF
cat >"$tmp/bin/scp" <<EOF
#!/bin/bash
[ \$# -eq 1 ] && exit 1   # the -O probe
printf 'scp' >> "$log"; printf ' [%s]' "\$@" >> "$log"; echo >> "$log"
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" TETHER_DIR="$tmp/targets" TETHER_MUX=0

out=$("$tether" keygen m1 --keys 3)
[ "$(grep -c '^NODEKEY=nodekey:' <<<"$out")" = 3 ] || fail "keygen --keys 3 did not print three nodekeys"
for f in client.private.json client-2.private.json client-3.private.json id_ed25519; do
	[ -s "$TETHER_DIR/m1/$f" ] || fail "$f missing"
done
line=$("$tether" bootstrap m1 linux)
[ "$(grep -o 'nodekey:' <<<"$line" | wc -l)" -eq 3 ] || fail "bootstrap does not allow every pool key"
"$tether" set-address m1 tcEXAMPLE >/dev/null
[ "$("$tether" list)" = "$(printf 'm1\tlinux')" ] || fail "list: $("$tether" list)"

: >"$log"
[ "$("$tether" ssh m1 hostname)" = ok ] || fail "ssh output"
call=$(grep '^ssh' "$log")
for want in "[-i] [$TETHER_DIR/m1/id_ed25519]" "[UserKnownHostsFile=$TETHER_DIR/m1/known_hosts]" \
	"[ProxyCommand=$tether proxy $TETHER_DIR/m1]" "[target] [hostname]"; do
	grep -qF -- "$want" <<<"$call" || fail "ssh call lacks $want: $call"
done

: >"$log"
"$tether" proxy m1 & p1=$!
sleep 0.5
"$tether" proxy m1 & p2=$!
wait "$p1" "$p2"
[ "$(grep -c ' 22$' "$log")" = 2 ] || fail "proxies did not dial"
[ "$(grep ' 22$' "$log" | sort -u | wc -l)" = 2 ] || fail "two proxies shared a client key: $(cat "$log")"

"$tether" keygen m2 >/dev/null
"$tether" set-address m2 tcSINGLE >/dev/null
: >"$log"
start=$SECONDS
"$tether" proxy m2 & p1=$!
sleep 0.5
"$tether" proxy m2 & p2=$!
wait "$p1" "$p2"
[ "$(grep -c ' tcSINGLE 22$' "$log")" = 2 ] || fail "single-key proxies did not both dial: $(cat "$log")"
[ $((SECONDS - start)) -ge 4 ] || fail "two proxies on one key ran at the same time"

: >"$log"
"$tether" forward m1 tcOTHER 18080:8080 & p1=$!
sleep 0.5
"$tether" proxy m1 & p2=$!
wait "$p1" "$p2"
grep -q ' forward tcOTHER 18080:8080$' "$log" || fail "forward not run: $(cat "$log")"
[ "$(grep -E ' (forward tcOTHER 18080:8080|22)$' "$log" | grep -o -- '--key=[^ ]*' | sort -u | wc -l)" = 2 ] ||
	fail "forward and proxy shared a client key: $(cat "$log")"

printf 'echo hi\n' >"$tmp/s.sh"
: >"$log"
"$tether" run m1 "$tmp/s.sh" 'a b' >/dev/null
grep -qF '[bash -s -- a\ b]' "$log" || fail "posix run: $(cat "$log")"

: >"$log"
rm -f "$tmp/ssh-stdin"
"$tether" spawn m1 --log '/tmp/my log' -- sleep 30 'a b' >/dev/null
grep -qF '[bash -s -- /tmp/my\ log sleep 30 a\ b]' "$log" || fail "spawn command: $(cat "$log")"
grep -q 'setsid' "$tmp/ssh-stdin" || fail "spawn sent no script"
if out=$("$tether" spawn m1 2>&1); then fail "spawn without a command succeeded"; fi
case "$out" in *usage*) ;; *) fail "spawn without a command said: $out" ;; esac
if command -v setsid >/dev/null 2>&1 || command -v perl >/dev/null 2>&1; then
	out=$(bash -s -- "$tmp/job.log" sleep 30 <"$tmp/ssh-stdin") || fail "spawn script: $out"
	pid=${out##* }
	[ "$(ps -o sid= -p "$pid" | tr -d ' ')" = "$pid" ] || fail "spawned job is not in its own session"
	kill "$pid"
	if bash -s -- /dev/null /nonexistent/cmd <"$tmp/ssh-stdin" 2>"$tmp/err"; then fail "a job that cannot start was reported as started"; fi
	grep -q 'ended within a second' "$tmp/err" || fail "no warning for a job that ended at once: $(cat "$tmp/err")"
fi

echo windows >"$TETHER_DIR/m1/os"
echo .config/me >"$TETHER_DIR/m1/remote-dir"
printf 'Write-Output hi\n' >"$tmp/x.ps1"
echo data >"$tmp/extra.txt"
: >"$log"
"$tether" run m1 --with "$tmp/extra.txt" "$tmp/x.ps1" -Flag 1 >/dev/null
grep -qF "[$tmp/extra.txt] [target:.config/me/run/extra.txt]" "$log" || fail "extra file not copied: $(cat "$log")"
grep -qF "[$tmp/x.ps1] [target:.config/me/run/x.ps1]" "$log" || fail "script not copied"
grep '^scp' "$log" | grep -qF '[-O]' || fail "scp without -O (tailcat has no SFTP)"
grep -qF '[powershell] [-NoProfile] [-ExecutionPolicy] [Bypass] [-File] [.config\me\run\x.ps1] [-Flag] [1]' "$log" ||
	fail "windows run command: $(grep '^ssh' "$log" | tail -1)"

: >"$log"
"$tether" spawn m1 --log 'C:\logs\j.txt' -- tool.exe "a b" "it's" >/dev/null
call=$(grep '^ssh' "$log" | tail -1)
for want in "FilePath = 'tool.exe'" "ArgumentList = @('\"a b\"', 'it''s')" "RedirectStandardOutput = 'C:\logs\j.txt'" \
	"RedirectStandardError = 'C:\logs\j.txt.err'" "Start-Process @o"; do
	grep -qF -- "$want" <<<"$call" || fail "windows spawn lacks $want: $call"
done

printf '#!/bin/bash\necho "\xc3\xa0 P\xc3\xa9kin, r\xc3\xa9p\xc3\xa9ter \xe6\x97\xa5\xe6\x9c\xac \xf0\x9f\x8e\x89"\n' >"$tmp/utf8.sh"
for os in linux windows; do
	echo "$os" >"$TETHER_DIR/m1/os"
	: >"$log"
	rm -f "$tmp/ssh-stdin"
	"$tether" push m1 "$tmp/utf8.sh" '%USERPROFILE%\x.sh' >/dev/null
	cmp -s "$tmp/utf8.sh" "$tmp/ssh-stdin" || fail "push to $os changed the bytes"
done
call=$(grep '^ssh' "$log" | tail -1)
grep -qF 'OpenStandardInput().CopyTo' <<<"$call" || fail "windows push does not copy raw stdin: $call"
if grep -qE 'Console\]::In|ReadToEnd|WriteAllText' <<<"$call"; then fail "windows push decodes text: $call"; fi

echo 1 >"$tmp/ssh-fails"
if out=$("$tether" ssh m1 hostname 2>&1); then fail "failed dial succeeded"; fi
case "$out" in *"may have been asleep"*) ;; *) fail "no hint after a failed dial: $out" ;; esac
[ "$(cat "$tmp/ssh-fails")" = 0 ] || fail "failed dial was retried"
[ "$("$tether" ssh m1 hostname 2>/dev/null)" = ok ] || fail "ssh after a failed dial"

echo "PASS test-tether"
