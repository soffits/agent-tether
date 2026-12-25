#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
tether=$here/scripts/tether
command -v python3 >/dev/null || { echo "SKIP: python3 needed to check the plist"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/release" "$tmp/sessions" "$tmp/targets"/{lin,mac,win}
calls=$tmp/calls.log
fail() { echo "FAIL: $*"; exit 1; }

stub() {
	printf '#!/bin/bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$calls" "$2" >"$tmp/bin/$1"
	chmod +x "$tmp/bin/$1"
}
stub uname 'cat "'"$tmp"'/os"'
stub id 'if [ "$1" = -u ]; then echo 1000; else exec /usr/bin/id "$@"; fi'
stub launchctl 'exit 0'
stub sleep 'exit 0'
stub systemctl 'case "$*" in *is-active*) [ -e "'"$tmp"'/signed-in" ] ;; *show-environment*) cat "'"$tmp"'/env" ;; esac'
stub curl 'while [ $# -gt 1 ]; do if [ "$1" = -o ]; then out=$2; fi; shift; done; cp "'"$tmp"'/release/$(basename "$1")" "$out"'

cat >"$tmp/driver" <<EOF
#!/bin/bash
echo "driver \$* dnt=\${DO_NOT_TRACK:-}" >> "$calls"
case "\$*" in
--version) echo "cua-driver VERSION" ;;
"telemetry status --json") echo '{ "enabled": false }' ;;
"permissions status --json") printf '  "accessibility": true,\n  "screen_recording": false,\n' ;;
exec*) shift; printf '<%s>' "\$@" ;;
esac
EOF
cat >"$tmp/release/_install-rust.sh" <<EOF
CUA_DRIVER_RS_BAKED_VERSION="1.2.0" # published-installer-version
echo "installer \$* version=\$CUA_DRIVER_RS_VERSION dnt=\$DO_NOT_TRACK" >> "$calls"
[ -f "\$(dirname "\$0")/_install-common.sh" ] || exit 9
mkdir -p "\$HOME/.local/bin"
sed "s/VERSION/\$CUA_DRIVER_RS_VERSION/" "$tmp/driver" > "\$HOME/.local/bin/cua-driver"
chmod +x "\$HOME/.local/bin/cua-driver"
EOF
: >"$tmp/release/_install-common.sh"
echo 'rm -f "$HOME/.local/bin/cua-driver"' >"$tmp/release/uninstall.sh"
sums() { (cd "$tmp/release" && shasum -a 256 _install-rust.sh uninstall.sh >SHA256SUMS); }
sums

script=$tmp/desktop-posix.sh
sed "s|^SESSIONS=.*|SESSIONS=($tmp/none $tmp/sessions)|" "$here/scripts/desktop-posix.sh" >"$script"
export PATH="$tmp/bin:$PATH" HOME="$tmp/home"
unit=$HOME/.config/systemd/user/cua-driver.service
plist=$HOME/Library/LaunchAgents/com.trycua.cua-driver.plist

echo Linux >"$tmp/os"
echo XDG_CURRENT_DESKTOP=GNOME >"$tmp/env"
out=$(bash "$script" install)
[[ $out == *'no desktop on this machine'* ]] || fail "installed on a machine without a desktop: $out"
[ ! -e "$HOME/.local/bin/cua-driver" ] || fail "driver installed without a desktop"

touch "$tmp/sessions/x.desktop"
cp "$tmp/release/_install-rust.sh" "$tmp/installer"
echo 'echo tampered' >>"$tmp/release/_install-rust.sh"
if bash "$script" install >/dev/null 2>&1; then fail "a changed installer was accepted"; fi
[ ! -e "$HOME/.local/bin/cua-driver" ] || fail "a changed installer was run"
cp "$tmp/installer" "$tmp/release/_install-rust.sh"

: >"$calls"
out=$(bash "$script" install)
grep -q '^installer --no-connect --no-test --no-modify-path version=1.2.0 dnt=1$' "$calls" || fail "installer call: $(grep ^installer "$calls")"
grep -q '^driver telemetry disable' "$calls" || fail "telemetry left on"
grep -q '^SERVICE=running' <<<"$out" || fail "status: $out"
grep -q '^TELEMETRY=off' <<<"$out" || fail "status: $out"
if grep -q 'user restart' "$calls"; then fail "driver started without a session"; fi
grep -q '^WantedBy=graphical-session.target' "$unit" || fail "unit is not bound to the desktop session"
grep -qx 'ExecStart=%h/.local/bin/cua-driver serve' "$unit" || fail "unit: $(cat "$unit")"

touch "$tmp/signed-in"
printf 'XDG_CURRENT_DESKTOP=KDE\nWAYLAND_DISPLAY=wayland-0\n' >"$tmp/env"
echo '# mine' >>"$unit"
sed 's/="1.2.0"/="1.3.0"/' "$tmp/installer" >"$tmp/release/_install-rust.sh"
sums
: >"$calls"
out=$(bash "$script" install)
grep -q '^DRIVER=1.3.0' <<<"$out" || fail "install did not update: $out"
grep -q '^# mine' "$unit" || fail "an update replaced the service file"
grep -q 'restart cua-driver.service' "$calls" || fail "driver not restarted"
grep -q '^driver kwin-capture on' "$calls" || fail "exact capture not turned on under KWin"
: >"$calls"
out=$(bash "$script" install --signed-in-browser)
grep -q '^SIGNED_IN_BROWSER=on' <<<"$out" || fail "--signed-in-browser had no effect: $out"
grep -qx 'ExecStart=%h/.local/bin/cua-driver serve --grant existing-profile' "$unit" || fail "unit lacks the grant"
if grep -q '^installer' "$calls"; then fail "same version installed again"; fi
bash "$script" uninstall >/dev/null
[ "$(bash "$script" status)" = DRIVER=missing ] || fail "driver left after uninstall"

echo Darwin >"$tmp/os"
for flag in "" --signed-in-browser; do
	out=$(bash "$script" install ${flag:+"$flag"})
	python3 -c '
import plistlib, sys
job = plistlib.load(open(sys.argv[1], "rb"))
grant = ["--grant", "existing-profile"] if sys.argv[2] else []
assert job["ProgramArguments"][1:] == ["serve", *grant, "--no-permissions-gate", "--no-automation-prompts"]
assert job["LimitLoadToSessionType"] == "Aqua" and job["KeepAlive"] and job["RunAtLoad"]
' "$plist" "$flag" || fail "plist: $(cat "$plist")"
done
grep -qx 'PERMISSION accessibility:true' <<<"$out" || fail "permissions not shown: $out"
grep -qx 'PERMISSION screen_recording:false' <<<"$out" || fail "permissions not shown: $out"
grep -q 'launchctl bootstrap gui/1000 ' "$calls" || fail "agent not loaded into the desktop session"

cat >"$tmp/bin/ssh" <<EOF
#!/bin/bash
printf '%s' "\${@: -1}" > "$tmp/command"
if [ -e "$tmp/run-remote" ]; then exec bash -c "\${@: -1}"; fi
EOF
cat >"$tmp/bin/scp" <<EOF
#!/bin/bash
[ \$# -eq 1 ] && exit 1
echo "scp \${*: -2}" >> "$calls"
EOF
chmod +x "$tmp/bin/ssh" "$tmp/bin/scp"
export TETHER_DIR="$tmp/targets" TETHER_MUX=0
unset TETHER_SSH TETHER_SCP
for t in lin:linux mac:macos win:windows; do
	echo "${t#*:}" >"$TETHER_DIR/${t%:*}/os"
	echo tcEXAMPLE >"$TETHER_DIR/${t%:*}/address"
done
windows_line() { sed "s/.*FromBase64String('\([^']*\)').*/\1/" "$tmp/command" | base64 -d; }

touch "$tmp/run-remote"
json='{"text":"it'"'"'s $HOME \"q\" \\ `x`","n":[1, 2]}'
[ "$("$tether" cua lin exec "$json" 'a b' '')" = "<$json><a b><>" ] || fail "arguments changed on the way"
: >"$calls"
"$tether" cua lin mcp >/dev/null
grep -q '^driver mcp --socket .cache/cua-driver/cua-driver.sock' "$calls" || fail "mcp does not use the running driver"
"$tether" cua mac mcp >/dev/null
grep -q '^driver mcp dnt' "$calls" || fail "macOS mcp got a socket"
rm "$HOME/.local/bin/cua-driver"
rc=0
"$tether" cua lin status 2>"$tmp/err" || rc=$?
[ "$rc" -eq 127 ] && grep -q 'tether desktop' "$tmp/err" || fail "a missing driver is not explained"

rm "$tmp/run-remote"
"$tether" cua win call click '{"path":"C:\\d\\","s":"a b"}' 'end\'
want='"call" "click" "{\"path\":\"C:\\d\\\\\",\"s\":\"a b\"}" "end\\"'
[ "$(windows_line)" = "$want" ] || fail "Windows quoting: $(windows_line)"
if grep -q '"' "$tmp/command"; then fail "the PowerShell command holds a double quote"; fi
"$tether" cua win mcp
[ "$(windows_line)" = '"mcp" "--socket" "\\.\pipe\cua-driver"' ] || fail "Windows mcp: $(windows_line)"
"$tether" desktop win install --signed-in-browser
grep -q 'desktop-windows.ps1 target:' "$calls" || fail "Windows script not copied"

touch "$tmp/run-remote"
out=$("$tether" desktop lin status)
grep -q '^DRIVER=missing' <<<"$out" || fail "tether desktop status: $out"

echo "PASS test-desktop"
