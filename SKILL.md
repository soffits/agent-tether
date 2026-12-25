---
name: agent-tether
description: Use when the user wants you (the agent) to reach, run commands on, copy files to, or keep permanent remote access to their own Windows, macOS or Linux machine, including before anyone signs in, without port forwarding or a VPN account. Sets up a tailcat SSH listener as a boot-time service, locked to your client key and SSH key, puts a desktop driver (cua-driver) in the signed-in session so you can see the screen, click and type, and covers status, updates, troubleshooting and removal.
version: 0.1.0
author: Sakina
license: MIT
---

# agent-tether

This skill gives you a permanent, private remote shell on a machine the user owns. It runs
[tailcat](https://github.com/tailscale/tailcat) (Tailscale's serverless netcat/SSH over
WireGuard and DERP relays; no Tailscale account) on the target as a boot-time service with a
fixed address. You connect with your own keys through `scripts/tether`. On a machine with a
desktop, setup also installs [cua-driver](https://github.com/trycua/cua), so you can see and use
the apps on its screen from the same shell.

Two locks protect the target, and both are always on:

1. **Tunnel lock**: `tailcat serve --allow=nodekey:<yours>` drops every WireGuard handshake
   that does not come from your tailcat client key. Others cannot even tell a server exists.
2. **SSH lock**: `--ssh-authorized-keys=<file> ssh` (tailcat's built-in SSH server) accepts only
   your SSH public key. No passwords.

Both connections are outbound from the target, so no inbound firewall rule or port forward is
needed.

Files in this skill (paths relative to the skill directory):

| File | Runs on | Purpose |
|---|---|---|
| `scripts/tether` | your side (bash) | keys, bootstrap line, ssh/scp/push/run, desktop driver, checks, proxy |
| `scripts/install-linux.sh` | target | systemd user service + linger, status, uninstall |
| `scripts/install-macos.sh` | target | LaunchDaemon, status, uninstall |
| `scripts/install-windows.ps1` | target | scheduled task (S4U at startup), status, uninstall |
| `scripts/desktop-posix.sh` | target, through `tether desktop` | cua-driver on Linux and macOS: install or update, status, uninstall |
| `scripts/desktop-windows.ps1` | target, through `tether desktop` | the same on Windows |

Keep one directory per target on your side (below: `$T`). It holds the target's address and
your keys for it. Treat it like a password store: whoever has it has a shell on the target.
`$T` can be a path, or just a name: names are looked up in `$TETHER_DIR` (default
`~/.local/share/agent-tether`), so `scripts/tether ssh my-laptop 'uname -a'` works once the
directory `$TETHER_DIR/my-laptop` exists. `scripts/tether list` shows the saved targets.

Do not trust the flag names in this file blindly. tailcat makes no CLI stability promises.
Before giving commands, check them against `tailcat --help`, `tailcat serve --help` and
`tailcat genkey --help` of the version that is installed (this skill was written against
v0.7.0). If they differ, follow the binary and tell the user.

## Step 1: ask first

Before any command, ask the user these questions in one go (use your question tool if you
have one). Explain the privilege question plainly.

1. **Which OS is the target?** Windows, macOS, or Linux. For Linux: which distro, and does it
   use systemd (`ps -p 1 -o comm=` prints `systemd`)? This installer needs systemd.
2. **Are you an administrator on it?** (Windows: can you open "Terminal (Admin)"? macOS/Linux:
   can you use `sudo`?) Without admin rights the service can only run after the user signs in.
3. **After setup, may I act as administrator without asking you each time?** Say it plainly:
   "If yes, anyone who gets my keys for this machine gets full admin control of it. If no, I
   work as your normal user and ask you to run the occasional admin command yourself."
   Default: no.
4. **Keep the machine awake on AC power?** A sleeping machine is unreachable, and the first connection after a pause often fails while it wakes. Default: no.
5. **Is there a reason not to let me use the desktop?** Say it plainly: "Setup also installs a
   desktop driver, so I can see your screen, click and type in your apps while you are signed
   in." It is part of the normal setup; leave Step 6 out if the user says no. The remote shell
   works without it. On Windows and macOS also ask whether you may use the browser they are
   signed in to (Step 6, "The user's own browser"). Default: no.
6. A short name for this machine (used for `$T` and nothing else).

## Step 2: look things up for that target

- Current tailcat install method for that OS, from
  https://github.com/tailscale/tailcat/blob/main/INSTALL.md . As of v0.7.0:
  - macOS: `brew install tailcat` (Homebrew); Nix and conda-forge also exist.
  - Windows: `scoop install tailcat` (Scoop main bucket), or the release zip from
    https://github.com/tailscale/tailcat/releases . INSTALL.md does not list winget; if the
    user prefers winget, check `winget search tailcat` before suggesting it.
  - Linux: `.deb`/`.rpm`/static tarball from the releases page, AUR `tailcat` or `tailcat-bin`,
    Nix, conda-forge. Avoid the Snap for this: it is strictly confined and keeps its config
    under `~/snap`.
- Install tailcat on your own side too, and check `tailcat version`. Your side and the
  target should run the same or close versions.

## Step 3: make your keys

```bash
T=~/.local/share/agent-tether/<target-name>
scripts/tether keygen "$T" --keys 4   # prints NODEKEY=nodekey:... (one per key) and SSH_PUBKEY=...
scripts/tether bootstrap "$T" linux   # or macos / windows; prints the one-time command
```

`keygen` is idempotent. `bootstrap` records the OS in `$T/os` and prints a single line with
your nodekeys and SSH public key already embedded, so the user never types a key.

Why several client keys: the DERP relay routes by node key, so two tailcat clients open at the
same time with the same client key take the route from each other, and new dials time out
while the target is fine. `tether` gives each live tailcat client its own key from the pool
(`client.private.json`, `client-2.private.json`, ...) and holds a lock on it while the
client lives (needs `flock`, which Linux has; elsewhere it uses the first key). When every
key is taken, a new client waits up to about a minute for one to free up, so with a single
key separate clients queue instead of colliding; a pool lets them run side by side. Normal
calls do not need a pool: they share one client (see "Using it"). The pool serves `ping`,
`check`, `forward` and the case of several tools using the same key folder. Every key in the
pool goes into the target's `--allow` list.

## Step 4: the one-time elevated bootstrap (the only step the user does)

Give the user exactly one line to paste, plus how to open the right terminal. It starts a
temporary listener with a throwaway address (`--key=new`), locked with the same two locks.
It runs elevated once, so the user never has to approve anything again.

**Linux / macOS**: install tailcat if missing (Step 2), open a terminal, paste the line from
`tether bootstrap`. It looks like:

```bash
bash -c 'sudo "$(command -v tailcat)" serve --key=new --allow=nodekey:<yours> --ssh-authorized-keys="ssh-ed25519 AAAA... agent-tether" ssh'
```

The `bash -c` wrapper makes it work from fish or zsh too; `command -v` finds tailcat even if
`sudo`'s PATH does not include it. The user types her password once for sudo. Your shell on
this listener is **root** (tailcat runs the session as the user running the listener). If
the user is not allowed to use sudo, use `tether bootstrap "$T" linux --no-sudo`; the
installer then runs as her and enabling lingering may need an admin later.

**Windows**: install tailcat in a normal PowerShell window first (Scoop refuses or warns when
run as admin). Then open **Terminal (Admin)** (right-click Start, or Win+X) and paste the line:

```powershell
tailcat serve --key=new --allow=nodekey:<yours> --ssh-authorized-keys="ssh-ed25519 AAAA... agent-tether" ssh
```

tailcat starts session shells with plain `CreateProcess`, so they inherit the listener's
token: an elevated listener gives you elevated PowerShell sessions. If the user is not an
admin, have her paste it into a normal window instead; the installer then falls back to an
at-logon task.

In both cases tailcat prints a line like
`# 🐈 Server listening with new address: tc...`. Ask the user to copy the `tc...` part and
paste it to you (copy/paste, never retype). Then:

```bash
scripts/tether set-address "$T" 'tc...'
scripts/tether check "$T"     # expect 4 x PASS; ignore the desktop driver line for now
```

Ask her to leave that window open until Step 5 is done.

## Step 5: convert it into the permanent service

You do this over the temporary session. The installer creates a saved server key with a fixed
DERP region (so the address never changes), the boot-time service, and prints `ADDRESS=tc...`.

**Linux** (session is root; pass the real user):

```bash
scripts/tether ssh "$T" 'loginctl list-users'   # find the user if you are not sure
scripts/tether run "$T" scripts/install-linux.sh install --user <user> \
  --client-nodekey "nodekey:..." --authorized-key "ssh-ed25519 AAAA... agent-tether" \
  [--privileged] [--stay-awake]
```

Result: `~<user>/.config/systemd/user/agent-tether.service` plus `loginctl enable-linger`, so
it starts at boot without a login. Why a user unit and not a system unit with `User=`: it is the
pattern proven on real machines, everything belongs to the user, and the user (or you,
unprivileged) can remove it without root. `--privileged` installs
`/etc/sudoers.d/agent-tether` (`<user> ALL=(ALL:ALL) NOPASSWD: ALL`, checked with
`visudo -cf` first) instead of running the listener as root: your shell stays a normal user,
admin actions are explicit `sudo -n ...` calls that land in the system log, and the grant is
one file to delete. `--stay-awake` masks the systemd sleep targets (desktop power settings
then cannot suspend either).

**macOS** (session is root):

```bash
scripts/tether run "$T" scripts/install-macos.sh install --user <user> \
  --client-nodekey "nodekey:..." --authorized-key "ssh-ed25519 AAAA... agent-tether" \
  [--privileged] [--stay-awake]
```

On a Mac the bootstrap can be skipped: the user can download `install-macos.sh` and run it
herself in Terminal, as herself (not with sudo), with the same options. It asks for her
password once, for the LaunchDaemon. If she cancels the password prompt, or anything else
stops it, running the same line again is safe: the saved key, and so the address, are kept.
Afterwards she sends you the `ADDRESS=` line; with `--open-settings` it also opens System
Settings at Full Disk Access with the tailcat binary shown in Finder.

tailcat comes from Homebrew: the installer runs `brew install tailcat` (as the user) when
Homebrew is there and tailcat is not. GitHub releases have no macOS build, so without
Homebrew build it from a release tag (`git clone --branch v0.7.0
https://github.com/tailscale/tailcat && cd tailcat && GOOS=darwin GOARCH=arm64 go build -o
tailcat-darwin-arm64 ./cmd/tailcat`) and pass `--tailcat <file> --tailcat-sha256 <hex>`;
the installer checks it and copies it into the agent folder.

Result: `/Library/LaunchDaemons/agent-tether.plist` with `UserName=<user>`, `RunAtLoad`,
`KeepAlive`, `ThrottleInterval 10`, log at `~<user>/.config/agent-tether/tailcat.log`. A
LaunchDaemon starts at boot, before login, and `UserName` drops it to the user. A LaunchAgent
(`~/Library/LaunchAgents`) would only run after she logs in, which is why it is not used for
the shell. macOS Remote Login stays off: tailcat brings its own SSH server.
`--stay-awake` runs `pmset -c sleep 0` (restored on uninstall). Note for the user: macOS
privacy protection (TCC) blocks the shell from Desktop, Documents and Downloads until the
tailcat binary is given Full Disk Access in System Settings; the installer prints which file.
A Homebrew upgrade moves the binary, so the grant may need switching on again.

**Windows** (session is elevated PowerShell):

```bash
scripts/tether push "$T" scripts/install-windows.ps1 '%TEMP%\agent-tether-install.ps1'
scripts/tether ssh "$T" 'powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\agent-tether-install.ps1" install -ClientNodeKey nodekey:... -AuthorizedKey "ssh-ed25519 AAAA... agent-tether"'
# optional: -Privileged  -NoSleepOnAC
```

Result: scheduled task `agent-tether`, trigger at startup, logon type S4U (no password
stored; Microsoft: runs non-interactively, without network credentials or access to
EFS-encrypted files), RunLevel `Limited`, or `Highest` with `-Privileged` (for an admin
account that is a full elevated token without UAC prompts). Restarts every minute if it dies,
no time limit, runs on battery. If the session is not elevated, Windows refuses S4U/at-startup
("Access is denied"), so the script registers an at-logon, Interactive task instead and says
so. `-NoSleepOnAC` sets sleep and hibernate on AC to never (restored on uninstall).

**Then, on your side** (all OSes):

```bash
cp "$T/address" "$T/address.bootstrap"
scripts/tether set-address "$T" '<ADDRESS from the installer output>'
scripts/tether check "$T"   # 4 x PASS: your key works, a fresh tailcat key and a fresh SSH key are refused
                             # and one INFO line on the desktop driver (Step 6)
```

Finally stop the temporary listener. Simplest: ask the user to press Ctrl+C in that window and
close it. Or end it yourself through the bootstrap address (this drops that session, which is
expected): on Linux/macOS run `pkill -f 'serve --key=new --allow=nodekey:<yours>'` in it;
on Windows, `Stop-Process -Id (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId`
(the session's PowerShell is a direct child of the listener). Point that one call at the
bootstrap address: `TETHER_ADDRESS="$(cat "$T/address.bootstrap")" scripts/tether ssh "$T" '...'`.

If the user agrees, test a reboot: reboot, wait, and run `tether check` without her signing
in. Tell her that a disk encryption password at boot (LUKS, FileVault after a restart) holds
the machine before the service can start; BitLocker with TPM-only unlock does not.

## Step 6: the desktop driver

One command, over the permanent service from Step 5 and never over the bootstrap session (that
one is root, and the driver belongs to the user):

```bash
scripts/tether desktop "$T"                               # install, or update to the latest release
scripts/tether desktop "$T" install --signed-in-browser   # also allow the user's own browser
scripts/tether desktop "$T" status
scripts/tether desktop "$T" uninstall
```

It downloads cua-driver's own installer from the GitHub release, checks it against the release's
`SHA256SUMS`, and runs it. That installer checks the driver itself (checksum, and the code
signature on macOS and Windows), 13 to 22 MB. Telemetry and the driver's update check are turned
off before the driver first starts. A Linux machine without a desktop is left alone. A machine
where nobody is signed in gets everything, and the driver starts at the next sign-in. The same
command updates the driver later and keeps an existing service file or task as it is.

The tether service itself cannot show or see windows, so the driver runs inside the signed-in
session and `tether cua` talks to it:

| OS | The driver runs as | Before it works |
|---|---|---|
| Windows | scheduled task `cua-driver-serve`, at logon, in the user's session; RunLevel `Highest` when the tether shell is elevated (`-Privileged`), else `Limited`, which cannot drive elevated windows | nothing |
| macOS | LaunchAgent `com.trycua.cua-driver` | two permissions, below |
| Linux | systemd user unit `cua-driver.service`, bound to `graphical-session.target` | nothing on X11; Wayland depends on the desktop, below |

**macOS permissions.** Only the user can give them, sitting at the Mac. The driver never asks by
itself; tell the user before you ask for them, then give this command for Terminal:

```bash
~/.local/bin/cua-driver permissions grant
```

macOS asks for Accessibility first, then for Screen Recording. Each prompt has **Open System
Settings**; there the user turns on the switch next to Cua Driver, and accepts **Quit & Reopen**
if macOS offers it. At the end macOS may ask once whether Cua Driver may take screenshots without
the picker: **Allow**. `tether desktop "$T" status` then shows both `PERMISSION` lines as `true`.
The permissions survive updates.

**Linux.** `scripts/tether cua "$T" doctor` says what works; believe it over this paragraph.
X11 works. On KDE Plasma Wayland, upstream calls support experimental: the installer turns on
exact window capture (`cua-driver kwin-capture on`), so listing, seeing and activating windows
work, and so do actions through the accessibility tree in apps that expose one. Raw mouse and
keyboard input into KDE windows needs upstream's KWin helper, which is built on the machine as
root and again after each KWin upgrade; without it such calls are refused with
`foreground_unavailable`. See
[platform support](https://cua.ai/docs/cua-driver/concepts/platform-support).

### Using the desktop

`tether cua "$T" ...` runs `cua-driver ...` on the target; arguments arrive unchanged, JSON
included.

```bash
scripts/tether cua "$T" call list_windows
scripts/tether cua "$T" call get_window_state '{"pid":844,"window_id":10725}' --screenshot-out-file shot.png
scripts/tether scp "$T" target:shot.png ./
scripts/tether cua "$T" call click '{"pid":844,"window_id":10725,"element_token":"..."}'
scripts/tether cua "$T" call --text get_guide '{"topic":"overview"}'   # the driver's own guide
scripts/tether cua "$T" mcp                                            # an MCP server over stdio
```

- If your agent speaks MCP, register `scripts/tether cua "$T" mcp` as a stdio server. It keeps one
  session open, which the browser tools need; separate `call`s cannot share a browser binding.
- Read the window before acting (`get_window_state`), act on an `element_token` from it, and read
  again. The driver works in the background where the app allows it, so the user can keep working.
- **Windows does not let a background program take the foreground**, so a click that needs the
  window in front can be refused, or the window can stay behind (`bring_to_front` answers
  `landed_on_target: false`). Prefer `element_token` actions, which need no foreground. For web
  pages use the browser tools.
- **Password sheets, permission prompts and UAC are the user's to answer.** Tell the user; do not
  look for a way around them.

### The user's own browser

The driver can always drive a separate browser of its own. With `--signed-in-browser` it may also
attach to the Chrome, Edge or Brave the user is running, with every account signed in there, so
turn it on only when the user agreed to that. Over MCP: `browser_prepare` with
`{"strategy":{"kind":"existing_profile"}}` and the window, then `get_browser_state`, then the page
tools. If remote debugging is off in that browser, the driver opens
`chrome://inspect/#remote-debugging` (`edge://`, `brave://`), turns it on, and restores it when the
last session ends; if the user turned it on, it stays on. On macOS 27 and later, attaching to
Chrome or Edge also needs Full Disk Access for `/Applications/CuaDriver.app`. To take the
permission back: `tether desktop "$T" uninstall`, then install again without the option.

## Step 7: using the shell

```bash
scripts/tether ssh "$T" 'uname -a'                     # one command
scripts/tether ssh "$T"                                # interactive shell
scripts/tether run "$T" ./job.sh arg1                  # POSIX: local script via bash -s
scripts/tether run "$T" --with data.json ./job.ps1 -X 1 # Windows: copied to <remote-dir>\run, run with -File
scripts/tether scp "$T" ./file target:/tmp/file        # copy (remote side is always "target:")
scripts/tether scp "$T" target:/var/log/syslog ./
scripts/tether push "$T" ./file '/tmp/file'            # copy through stdin, byte for byte (Windows paths too; no BOM, no re-encoding)
scripts/tether ping "$T"                               # tunnel only; says DERP or direct path
scripts/tether forward "$T" <address> 18080:8080      # tailcat forward to a service that accepts the same client keys
scripts/tether stop "$T"                               # close the shared connection now
scripts/tether spawn "$T" --log /tmp/job.log -- ./build.sh   # detached job: own session, outlives the call, prints its pid
```

- **One shared connection per target.** `ssh`, `run`, `push` and `scp` calls are channels on
  one SSH connection (OpenSSH `ControlMaster`/`ControlPersist`) carried by one tailcat client.
  The first call opens it, later calls, parallel or not, attach in milliseconds, and it closes
  by itself after `TETHER_MUX_IDLE` seconds (default 300) without a running command. So many
  agents or scripts can use one target at once and a long command does not block short ones.
  The setup is serialized with a lock held only while the connection opens, so concurrent
  first calls open exactly one; the tailcat client runs with its stderr in `$T/tunnel.log`
  (shown on a failed open). A crashed caller only loses its own channel. A crashed master
  takes its tailcat client with it (stdin closes) and the next call opens a new one.
  `TETHER_MUX=0` turns sharing off (one connection per call, needs no `flock`).
- `ping`, `check` and `forward` need a client key themselves. They close an idle shared
  connection first; while commands still run through it, `ping` and `forward` fail at once
  with a message and `check` skips the tests that need the key (it prints `SKIP`).
- **Detach anything longer than a few seconds.** A running call holds a channel on the shared
  connection for as long as it waits, and if the connection drops the command ends with it.
  Start long work detached in its own short call and read its log in later calls (see "Long
  jobs" below).

- **Copies** use scp's legacy protocol (`-O`), because tailcat's SSH server has no SFTP.
  On Windows, `target:` paths are relative to the user's home; an absolute path needs a
  leading slash (`target:/D:/dir/file`).
- **`run` on Windows** copies the script (and any `--with` files) to `<remote-dir>\run\`
  (`$T/remote-dir`, default `.config/agent-tether`) and runs it with
  `powershell -NoProfile -ExecutionPolicy Bypass -File`. Inline PowerShell sent through ssh
  breaks on quotes and `$env:`, so put anything longer than one line in a script.
- **POSIX targets**: the command runs through the user's login shell with `-c`, which may be
  fish. For anything beyond a simple command use `tether run` (it sends `bash -s`) or wrap in
  `bash -c '...'`. PATH in the session is minimal (`/usr/local/bin:/usr/bin:/bin`); use full
  paths or `bash -lc` for Homebrew, `~/.local/bin`, etc.
- **Windows targets**: commands run in PowerShell (`pwsh` if installed, else Windows PowerShell
  5.1). Write PowerShell, not cmd. A session under the S4U task runs in session 0: it cannot
  show windows on the user's desktop.
- **Admin actions**: privileged Linux/macOS: `sudo -n <cmd>`. Privileged Windows: the shell is
  already elevated. Unprivileged: give the user the exact command to run in her own admin
  terminal, and say why.
- **Long jobs**: the job dies with the SSH session, and a call that waits holds a channel on
  the shared connection. Anything longer than a few seconds runs detached, started in its own
  short call, and its log is read in later calls. `tether spawn "$T" --log FILE -- <command>
  [args...]` starts it in a new session on Linux and macOS (`setsid`, else perl or python3),
  with stdin from `/dev/null` and stdout and stderr appended to FILE (default: discarded),
  prints `spawned pid N`, and exits 1 if the job is gone after a second, so a command that
  cannot start is not silent. On Windows it uses `Start-Process` (hidden window; with
  `--log`, stderr goes to FILE.err). The command runs with the session's minimal PATH and
  from the home folder: give full paths, or use `-- bash -lc '<shell line>'`. Do not rely on
  `nohup` on macOS: the service has no console, `nohup` fails with `can't detach from
  console` (exit 127) and the command never starts; a plain `cmd </dev/null >log 2>&1 &`
  survives, `spawn` is the same with its own session and a check. Linux alternative:
  `systemd-run --user <cmd>`; Windows alternative: a one-shot scheduled task.

## Flaky dials

A call that fails with ssh exit 255 and `tether: could not open the connection`,
`Connection timed out during banner exchange`, `Connection closed by UNKNOWN port 65535` or
`Dial: context deadline exceeded` (the last one in `$T/tunnel.log`) means the connection did
not open. The command did not run, or the connection died under it. It says nothing about the
command itself.

What it usually is: the target was asleep. A Mac with the default power settings idle-sleeps
within minutes and wakes for short windows (Power Nap, 2 to 45 seconds) to check in; tailcat
is suspended while it sleeps. A ping can be answered at the start of a window and the machine
sleeps again before the TCP connection opens, and tailcat gives up a dial after 10 seconds.
The relay is not involved. The first call after a pause is the one that fails; once the shared
connection is up, later calls reuse it and do not dial.

What to try:

1. Rerun the call. `tether` does not retry for you. A few seconds apart, up to three times,
   before concluding anything about the machine.
2. `tether ping <target>` shows whether the tunnel answers (it needs a free client key, so it
   fails at once while commands run through the only key; then the connection is up and the
   target is awake).
3. If every call times out while the target is fine, a second tailcat client may be using the
   same key, or a half-open connection may be stuck: `tether stop <target>`, then rerun;
   `pgrep -af bin/tailcat` on your side shows leftovers.
4. Fix it on the target: install with `--stay-awake` (macOS: `pmset -c sleep 0`) so it stays
   up on AC power, or ask the user to keep it awake.

Dials fail more often the longer a call keeps the target busy and the link idle, so run long
commands detached on the target (see "Long jobs") and poll them with short calls.

## Status

```bash
scripts/tether run "$T" scripts/install-linux.sh status       # Linux (as the user)
scripts/tether ssh "$T" 'sudo -n launchctl print system/agent-tether | head -20'   # macOS (print needs root)
scripts/tether ssh "$T" 'Get-ScheduledTask agent-tether | Select TaskName,State; Get-ScheduledTaskInfo agent-tether'  # Windows
```

## Uninstall

Remove the desktop driver first, while you still have the shell:
`scripts/tether desktop "$T" uninstall` (it runs the uninstaller of the installed cua-driver
release; macOS keeps the two permissions until the user removes them in System Settings).

Before removing it remotely, tell the user: "I am connected through the service I am about
to remove, so my connection will drop in the middle. That is expected. Afterwards you can check
it is gone with: <the status command for her OS>."

Each installer's `uninstall` is idempotent and removes: the service/task/daemon, the sudoers
drop-in (if any), the stay-awake change (if it made one), lingering (if it enabled it), the
saved tailcat key, and the `agent-tether` folder. It does the service stop **last**, so
everything else is already gone when the session dies, and writes a log to
`~/agent-tether-uninstall.log` (`%USERPROFILE%\agent-tether-uninstall.log` on Windows).
tailcat itself stays installed; ask the user whether to remove it too
(`brew uninstall tailcat`, `scoop uninstall tailcat`, or her package manager).

- **Linux**: copy the script over, then run it detached (a transient systemd unit, so it
  survives the service's cgroup being stopped; a plain `nohup` child would be killed with it):
  ```bash
  scripts/tether push "$T" scripts/install-linux.sh /tmp/agent-tether-install.sh
  scripts/tether ssh "$T" 'bash /tmp/agent-tether-install.sh uninstall --detach'
  ```
  Removing the sudoers drop-in or unmasking sleep needs root: works if privileged (it uses
  `sudo -n`), otherwise the log lists the commands for the user.
- **macOS** (needs root, so privileged mode, or the user runs it):
  ```bash
  scripts/tether push "$T" scripts/install-macos.sh /tmp/agent-tether-install.sh
  scripts/tether ssh "$T" 'sudo -n bash /tmp/agent-tether-install.sh uninstall --user <user>'
  ```
- **Windows**: a running `tailcat.exe` cannot be deleted or replaced while it runs, and it
  carries your session, so run the uninstaller from a one-shot task 15 seconds later; it
  removes the task and folder, then stops the listener process:
  ```bash
  scripts/tether push "$T" scripts/install-windows.ps1 '%TEMP%\agent-tether-install.ps1'
  scripts/tether ssh "$T" 'powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\agent-tether-install.ps1" uninstall -Detach'
  ```

Manual removal for the user, at the machine (give her the block for her OS):

```bash
# Linux
systemctl --user disable --now agent-tether
rm -f ~/.config/systemd/user/agent-tether.service
rm -rf ~/.config/agent-tether
sudo rm -f /etc/sudoers.d/agent-tether
sudo loginctl disable-linger "$USER"     # only if nothing else needs lingering
sudo systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target   # only if stay-awake was used

# macOS
sudo launchctl bootout system/agent-tether
sudo rm -f /Library/LaunchDaemons/agent-tether.plist /etc/sudoers.d/agent-tether
rm -rf ~/.config/agent-tether
```

```powershell
# Windows, in Terminal (Admin)
Unregister-ScheduledTask -TaskName agent-tether -Confirm:$false
Get-Process tailcat -ErrorAction SilentlyContinue | Stop-Process -Force   # stops every tailcat
Remove-Item -Recurse -Force "$env:USERPROFILE\.config\agent-tether"
```

Then clean up your side: `scripts/tether forget "$T"` (deletes the keys and address).

## Troubleshooting

- **`tether cua`: no daemon, or `SERVICE=stopped`.** Rerun `tether desktop "$T"`; if it still does
  not start, `tether cua "$T" doctor`. `SERVICE=waiting for sign-in` needs the user to sign in.
- **`tether cua` lists no windows, or has no screenshot, on macOS.** A permission is missing: see
  "macOS permissions" in Step 6.
- **`tether check`: ping with your key fails.** Target off, asleep, offline, or the service is
  not running. Ask the user to look at the status command for her OS. Public DERP relays are
  rate-limited and best effort; retry after a minute.
- **New dials time out while another connection to the same target is open.** Two tailcat
  clients use the same client key (`tether ssh` calls share one client, so this is a `ping`,
  a `forward` or another tool). Make a pool (`tether keygen "$T" --keys 4`), add the new
  nodekeys to the target's `--allow` list (rerun the installer with every `--client-nodekey`).
- **Ping works, SSH login fails.** Wrong or missing `authorized_keys` in the agent-tether
  folder, or the key line has options (`command=`, `from=`): tailcat rejects those.
- **Freshly generated key is accepted.** `--allow` is missing: fix it now; the address alone is
  then a credential.
- **Linux: `Failed to connect to bus` from `systemctl --user` over SSH.** Set
  `XDG_RUNTIME_DIR=/run/user/$(id -u)` and
  `DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus` (the installer does this).
- **Linux: works only while logged in.** Lingering is off: `sudo loginctl enable-linger <user>`.
- **Linux: odd errors from simple commands.** The login shell is fish or zsh: use
  `tether run` / `bash -c`.
- **Windows: "Access is denied" registering the task.** Not elevated; the script falls back
  to at-logon. Rerun from an elevated session for at-startup.
- **Windows: task runs, but the key is not found.** Under S4U the profile environment can
  differ; the installer passes absolute paths for this reason. Keep them absolute.
- **Windows: unreachable after power-on but fine after restart.** Fast Startup resumes
  instead of booting; try a restart, or turn Fast Startup off.
- **Host key warning after reinstall.** A new address gets a new known-hosts alias
  automatically; a reused address with a new host key (tailcat's host key lives in the
  listener user's config folder) means something changed: ask before deleting
  `$T/known_hosts`.

## Security notes (tell the user the short version)

- What the locks protect: without your tailcat client key the target ignores the connection;
  without your SSH key the SSH server refuses it. The address is also a secret (it contains a
  WireGuard pre-shared key), but the setup does not rely on it staying secret.
- Your `$T` directory holds all three (address, client key, SSH key): protect it. To revoke
  access, uninstall, or reinstall with new keys.
- With "privileged" on, your keys are admin keys for that machine.
- With the desktop driver on, your keys also show and drive whatever is on the signed-in screen;
  with `--signed-in-browser`, the accounts in that browser too.
- tailcat is a Tailscale project but its README says: "Tailcat is free to use, but it comes
  with no API or CLI stability promises: the Go API, the CLI flags and output, and the wire
  format may all change. The public rate-limited Tailcat DERP relays have no uptime SLAs or
  throughput targets, and we may revoke access to them at any time, for any reason." Traffic
  stays end-to-end encrypted when relayed. For independence from the public relays, tailcat
  supports running your own DERP server (`tailcat genkey --region=<your-derp-host>`).
