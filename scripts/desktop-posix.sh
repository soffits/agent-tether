#!/usr/bin/env bash
set -euo pipefail

usage() {
	cat <<'USAGE'
Desktop driver (cua-driver, https://github.com/trycua/cua) for a tether target
on Linux or macOS. Run it as the signed-in user, never as root.

  desktop-posix.sh install [--signed-in-browser] [--version X.Y.Z]
  desktop-posix.sh status
  desktop-posix.sh uninstall

install    installs the release, or updates to it when an older one is there,
           turns telemetry and the update check off, and keeps the driver
           running in the desktop session: a systemd user service bound to
           graphical-session.target, or a LaunchAgent. A service file that
           already exists is kept.
           --signed-in-browser lets the driver attach to the user's running,
           signed-in browser (rewrites the service file; off by default)
uninstall  runs the uninstaller of the installed release
USAGE
}

die() { echo "desktop-posix: $*" >&2; exit 1; }
log() { echo "agent-tether: $*"; }

ACTION=${1:-}
[ $# -gt 0 ] && shift
BROWSER=0
VERSION=""
while [ $# -gt 0 ]; do
	case "$1" in
	--signed-in-browser) BROWSER=1; shift ;;
	--version) VERSION=${2:-}; shift 2 ;;
	*) die "unknown option: $1" ;;
	esac
done

OS=$(uname -s)
LABEL=com.trycua.cua-driver
DRIVER=$HOME/.local/bin/cua-driver
SOURCE=https://raw.githubusercontent.com/trycua/cua
RELEASES=https://github.com/trycua/cua/releases/download
if [ "$OS" = Darwin ]; then
	SERVICE_FILE=$HOME/Library/LaunchAgents/$LABEL.plist
else
	SERVICE_FILE=$HOME/.config/systemd/user/cua-driver.service
	export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
	export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
fi
SESSIONS=(/usr/share/wayland-sessions /usr/share/xsessions)
export DO_NOT_TRACK=1 CUA_DRIVER_RS_UPDATE_CHECK=false

fetch() {
	curl -fsSL --retry 3 --connect-timeout 20 -o "$2" "$1" || die "could not download $1"
}

sha256() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

fetch_release_script() {
	local name=$1 want
	fetch "$RELEASES/cua-driver-rs-v$VERSION/SHA256SUMS" "$WORK/SHA256SUMS"
	fetch "$RELEASES/cua-driver-rs-v$VERSION/$name" "$WORK/$name"
	want=$(awk -v n="$name" '$2 == n { print $1 }' "$WORK/SHA256SUMS")
	[ -n "$want" ] && [ "$(sha256 "$WORK/$name")" = "$want" ] || die "$name does not match the checksum of release $VERSION"
}

latest_version() {
	fetch "$SOURCE/main/libs/cua-driver/scripts/_install-rust.sh" "$WORK/latest"
	sed -n 's/^CUA_DRIVER_RS_BAKED_VERSION="\([0-9.]*\)".*/\1/p' "$WORK/latest"
}

installed_version() {
	if [ -x "$DRIVER" ]; then "$DRIVER" --version | awk '{ print $NF }'; fi
}

has_desktop() {
	[ "$OS" = Darwin ] || compgen -G "${SESSIONS[0]}/*.desktop" >/dev/null || compgen -G "${SESSIONS[1]}/*.desktop" >/dev/null
}

session_open() {
	if [ "$OS" = Darwin ]; then
		launchctl print "gui/$(id -u)" >/dev/null 2>&1
	else
		systemctl --user --quiet is-active graphical-session.target
	fi
}

write_service() {
	mkdir -p "$(dirname "$SERVICE_FILE")"
	if [ "$OS" = Darwin ]; then
		cat >"$SERVICE_FILE" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/Applications/CuaDriver.app/Contents/MacOS/cua-driver</string>
		<string>serve</string>
$(if [ "$BROWSER" -eq 1 ]; then printf '\t\t<string>--grant</string>\n\t\t<string>existing-profile</string>'; fi)
		<string>--no-permissions-gate</string>
		<string>--no-automation-prompts</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>CUA_DRIVER_RS_UPDATE_CHECK</key>
		<string>false</string>
	</dict>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
</dict>
</plist>
PLIST
	else
		cat >"$SERVICE_FILE" <<UNIT
[Unit]
Description=cua-driver desktop driver
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Environment=CUA_DRIVER_RS_UPDATE_CHECK=false
ExecStart=%h/.local/bin/cua-driver serve$(if [ "$BROWSER" -eq 1 ]; then echo ' --grant existing-profile'; fi)
Restart=on-failure
RestartSec=2

[Install]
WantedBy=graphical-session.target
UNIT
	fi
}

restart_service() {
	if [ "$OS" = Darwin ]; then
		if ! session_open; then return 0; fi
		launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
		for _ in 1 2 3 4 5 6 7 8 9 10; do
			if launchctl bootstrap "gui/$(id -u)" "$SERVICE_FILE" 2>/dev/null; then return 0; fi
			sleep 1
		done
		die "launchctl could not load $SERVICE_FILE"
	fi
	systemctl --user daemon-reload
	systemctl --user --quiet enable cua-driver.service
	if session_open; then systemctl --user restart cua-driver.service; fi
}

wait_for_driver() {
	for _ in $(seq 1 20); do
		if "$DRIVER" status >/dev/null 2>&1; then return 0; fi
		sleep 1
	done
	die "installed, but the driver did not start; see: cua-driver doctor"
}

on_kwin_wayland() {
	[ "$OS" = Linux ] && systemctl --user show-environment 2>/dev/null | grep '^XDG_CURRENT_DESKTOP=.*KDE' >/dev/null &&
		systemctl --user show-environment | grep '^WAYLAND_DISPLAY=' >/dev/null
}

do_install() {
	local have
	if ! has_desktop; then
		log "no desktop on this machine, so no desktop driver"
		return 0
	fi
	have=$(installed_version)
	if [ -z "$VERSION" ]; then VERSION=$(latest_version); fi
	case "$VERSION" in *[!0-9.]* | "") die "could not tell which release to install" ;; esac
	if [ "$have" = "$VERSION" ]; then
		log "cua-driver $VERSION is already installed"
	else
		log "installing cua-driver $VERSION${have:+ over $have}"
		fetch_release_script _install-rust.sh
		fetch "$SOURCE/cua-driver-rs-v$VERSION/libs/cua-driver/scripts/_install-common.sh" "$WORK/_install-common.sh"
		CUA_DRIVER_RS_VERSION=$VERSION bash "$WORK/_install-rust.sh" --no-connect --no-test --no-modify-path </dev/null
		[ "$(installed_version)" = "$VERSION" ] || die "the installer ended without installing $VERSION"
	fi
	"$DRIVER" telemetry disable >/dev/null
	if [ "$BROWSER" -eq 1 ] || [ ! -e "$SERVICE_FILE" ]; then write_service; fi
	restart_service
	if session_open; then
		wait_for_driver
		if on_kwin_wayland; then "$DRIVER" kwin-capture on; fi
	else
		log "nobody is signed in; the driver starts at the next sign-in"
	fi
	do_status
}

do_status() {
	local grants=off
	if [ ! -x "$DRIVER" ]; then
		if has_desktop; then echo "DRIVER=missing"; else echo "DRIVER=none (no desktop)"; fi
		return 0
	fi
	echo "DRIVER=$(installed_version)"
	if [ ! -e "$SERVICE_FILE" ]; then
		echo "SERVICE=missing"
	elif "$DRIVER" status >/dev/null 2>&1; then
		echo "SERVICE=running"
	elif session_open; then
		echo "SERVICE=stopped"
	else
		echo "SERVICE=waiting for sign-in"
	fi
	if grep -qs 'existing-profile' "$SERVICE_FILE"; then grants=on; fi
	echo "SIGNED_IN_BROWSER=$grants"
	echo "TELEMETRY=$("$DRIVER" telemetry status --json | grep '"enabled": *false' >/dev/null && echo off || echo on)"
	if [ "$OS" = Darwin ]; then
		"$DRIVER" permissions status --json | grep -E '"(accessibility|screen_recording)":' | tr -d ' ,"' | sed 's/^/PERMISSION /' || true
	fi
}

do_uninstall() {
	VERSION=$(installed_version)
	if [ -z "$VERSION" ]; then
		log "cua-driver is not installed"
		return 0
	fi
	fetch_release_script uninstall.sh
	bash "$WORK/uninstall.sh" </dev/null
	if [ "$OS" = Linux ]; then systemctl --user daemon-reload || true; fi
}

[ "$(id -u)" -ne 0 ] || die "run it as the signed-in user, not as root"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
case "$ACTION" in
install) do_install ;;
status) do_status ;;
uninstall) do_uninstall ;;
*) usage >&2; exit 2 ;;
esac
