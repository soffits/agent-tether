# agent-tether

Let your AI agent reach your own Windows, macOS or Linux machine whenever it is switched on,
through a private, key-locked SSH tunnel, with no port forwarding, VPN account or open
firewall port. On a machine with a desktop, the agent can also see the screen, click and type.

agent-tether is an agent skill ([`SKILL.md`](SKILL.md)) plus a few small scripts. The agent
(Hermes Agent, Claude Code, or any agent that can run shell commands and read skills) walks you
through setup: you paste one command on your machine, once, and the agent does the rest.

It is built on [tailcat](https://github.com/tailscale/tailcat), Tailscale's serverless
netcat/SSH over WireGuard. tailcat needs no Tailscale account and no root to run.

## How it works

```
 your machine (target)                                     agent's machine
 ┌──────────────────────────────────────┐                 ┌─────────────────────────────┐
 │ boot-time service:                   │   WireGuard     │ scripts/tether ssh <dir> ...│
 │ tailcat serve --key=<saved, fixed>   │◄──────────────► │   ssh + ProxyCommand:       │
 │   --allow=nodekey:<agent's key>      │  via DERP relay │   tailcat --key=<client>    │
 │   --ssh-authorized-keys=<agent pub>  │  or direct UDP  │           <address> 22      │
 │   ssh                                │                 │                             │
 └──────────────────────────────────────┘                 └─────────────────────────────┘
        outbound connections only                          <dir>: address + keys
```

- The target keeps a **fixed address** (a saved tailcat key with its relay region baked in).
- **Lock 1, the tunnel**: only the agent's tailcat client key may connect (`--allow`). Anyone
  else's handshake is silently ignored.
- **Lock 2, SSH**: tailcat's built-in SSH server accepts only the agent's SSH public key.
- Both sides only make outbound connections, so nothing needs to be opened on your router or
  firewall.

## Status

| OS | Service | Status |
|---|---|---|
| Linux (systemd) | systemd user unit + lingering | pattern tested on a real machine |
| Windows 10/11 | scheduled task, at startup, S4U | pattern tested on a real machine |
| macOS | LaunchDaemon with `UserName` | tested on a real Mac (macOS 27, Apple Silicon, Homebrew tailcat) |

The elevated one-paste bootstrap, the privileged option (sudoers drop-in / `RunLevel Highest`)
and remote self-removal are new and not yet verified on real machines.

## Setup

Ask your agent to set up remote access with this skill. It will:

1. **Ask** which OS your machine runs, whether you are an admin there, whether it may act as
   admin later, whether to keep the machine awake, and whether anything speaks against it using
   your desktop.
2. **Look up** the current tailcat install method for your OS:
   - macOS: `brew install tailcat`
   - Windows: `scoop install tailcat`, or the zip from the
     [releases page](https://github.com/tailscale/tailcat/releases)
   - Linux: `.deb` / `.rpm` / tarball from the releases page, or AUR `tailcat` / `tailcat-bin`
   - See tailcat's [INSTALL.md](https://github.com/tailscale/tailcat/blob/main/INSTALL.md).
3. **Give you one line to paste**, with its keys already filled in:
   - Linux / macOS: paste into a terminal; you type your password once for `sudo`.
   - Windows: paste into **Terminal (Admin)**; you confirm the UAC prompt once.
   It prints `Server listening with new address: tc...`. Copy that address back to the agent.
   This listener is temporary and uses a throwaway address.
4. **Install the permanent service** through that temporary session, check that its own keys
   work and that unknown keys are refused, and switch to the new fixed address. Then you close
   the temporary window.
5. **Install the desktop driver**, [cua-driver](https://github.com/trycua/cua), if the machine has
   a desktop. On a Mac you then run one command and turn on two switches in System Settings,
   Accessibility and Screen Recording.

From then on the machine is reachable whenever it is on, before anyone signs in. (A disk
encryption password at boot, such as LUKS, or FileVault after a restart, holds the machine
until it is entered.)

### Running the installers yourself

The installers live in `scripts/`; their options are documented at the top of each file:

```bash
# Linux, as the user (or as root with --user NAME)
scripts/install-linux.sh install --client-nodekey nodekey:<hex> --authorized-key "ssh-ed25519 AAAA... agent-tether"

# macOS, as the user (asks for the password once; safe to rerun, keeps the address)
scripts/install-macos.sh install --client-nodekey nodekey:<hex> --authorized-key "ssh-ed25519 AAAA... agent-tether"
```

```powershell
# Windows, from an elevated PowerShell
powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 install -ClientNodeKey nodekey:<hex> -AuthorizedKey "ssh-ed25519 AAAA... agent-tether"
```

Optional flags: `--privileged` / `-Privileged` (agent may act as admin without asking),
`--stay-awake` / `-NoSleepOnAC` (no sleep on AC power). `--client-nodekey` can be repeated,
one per agent client key.

On macOS the installer uses Homebrew's tailcat (installing it if needed). Without Homebrew,
build tailcat from a release tag and pass `--tailcat FILE --tailcat-sha256 HEX`.
`--open-settings` opens System Settings at Full Disk Access, which the shell needs to read
Desktop, Documents and Downloads.

Everything on the target lives in one folder: `~/.config/agent-tether/`
(`%USERPROFILE%\.config\agent-tether\` on Windows): the server key, its address, and the
agent's authorized SSH key.

## Using it (agent side)

```bash
scripts/tether keygen my-laptop --keys 4     # agent's client keys + SSH key
scripts/tether set-address my-laptop 'tc...' # the target's address
scripts/tether check my-laptop               # positive and negative connection tests
scripts/tether ssh my-laptop 'uname -a'
scripts/tether stop my-laptop                # close the shared connection (it also closes when idle)
scripts/tether run my-laptop ./script.sh     # Linux/macOS: bash -s; Windows: a .ps1 run with -File
scripts/tether scp my-laptop ./file target:/tmp/
scripts/tether spawn my-laptop --log /tmp/job.log -- ./build.sh   # a detached job that outlives the call
scripts/tether desktop my-laptop             # install or update the desktop driver
scripts/tether cua my-laptop call list_windows   # use it
scripts/tether list
```

### The desktop

`tether desktop <target>` installs cua-driver from its official release after checking the
checksum, turns its telemetry off, and runs it in the signed-in session (a logon task on Windows,
a LaunchAgent on macOS, a systemd user service on Linux). Run it again to update. The driver only
works while you are signed in. It uses your running, signed-in browser only when it was installed
with `--signed-in-browser`. On Linux, X11 works and KDE Plasma Wayland is partly supported.
Details: Step 6 in [`SKILL.md`](SKILL.md).

A target is a directory of keys and the address; a bare name like `my-laptop` means
`$TETHER_DIR/my-laptop` (default `~/.local/share/agent-tether`). Linux and macOS sessions
use your login shell; Windows sessions use PowerShell.

All `ssh`, `run`, `push` and `scp` calls to one target share a single SSH connection (OpenSSH
`ControlMaster` over one tailcat client): the first call opens it, every later call, in
parallel or not, is a channel on it, and it closes by itself after `TETHER_MUX_IDLE` seconds
(default 300) with nothing running. A long command therefore never blocks a short one. Two
rules keep it safe: only one call at a time sets the connection up (a lock held just for
that), and the tailcat client holds a lock on its key for as long as it lives. It needs bash 4
and `flock`; without them, or with `TETHER_MUX=0`, every call opens its own connection.

The relay routes by node key, so two tailcat clients with the same key take the route from
each other. `tether` therefore locks the key a client uses and, when none is free, waits for
one, so with a single key separate connections queue. `ping`, `check` and `forward` need a key
of their own: they close an idle shared connection first, and `ping` and `forward` fail at
once while commands still run through a single key.

Run anything that takes more than a few seconds detached on the target and poll its log: a
call that waits holds a channel, and a dropped connection ends it. `tether spawn <target>
[--log FILE] -- <command> [args...]` does that: the job starts in its own session
(`setsid`, else perl or python3; PowerShell `Start-Process` on Windows), output is appended to
FILE, it prints the pid, and it fails if the job is gone after a second. Do not use `nohup`
on macOS targets: the service has no console, so `nohup` stops with `can't detach from
console` and exit 127 and the command never starts.

## Security model

- Two independent locks (tunnel key and SSH key), both required. The address is also secret,
  but security does not depend on it.
- The agent's folder for your machine holds everything needed to log in. If you enable the
  privileged option, it is effectively an admin key to your machine. Say no unless you need it.
- Linux privileged mode is a sudoers drop-in (`/etc/sudoers.d/agent-tether`), not a root
  listener: the shell stays your user, and admin actions are explicit `sudo` calls that show up
  in the system log.
- tailcat is an open-source Tailscale project. Its README states that it "comes with no API or
  CLI stability promises" and that the public DERP relays "have no uptime SLAs or throughput
  targets, and we may revoke access to them at any time, for any reason." Relayed traffic is
  still end-to-end encrypted. You can [run your own DERP relay](https://github.com/tailscale/tailcat#bring-your-own-derp-relay).

## Troubleshooting

- **Unreachable**: machine asleep, off, offline, or the service stopped. Check status:
  - Linux: `systemctl --user status agent-tether` and `loginctl show-user "$USER" -p Linger`
  - macOS: `sudo launchctl print system/agent-tether`
  - Windows: `Get-ScheduledTask agent-tether`
  A Mac that idle-sleeps answers only in short wake windows, so the first connection after a
  pause can fail with `Dial: context deadline exceeded`; install with `--stay-awake`.
- **Linux: only works while logged in**: `sudo loginctl enable-linger "$USER"`.
- **Linux over SSH: `systemctl --user` cannot connect to the bus**: set
  `XDG_RUNTIME_DIR=/run/user/$(id -u)` and
  `DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus`.
- **Windows: "Access is denied" when installing**: run from an elevated prompt. Without it the
  installer uses an at-logon task, which is reachable only after you sign in.
- **macOS: shell cannot read Desktop/Documents**: give the tailcat binary Full Disk Access in
  System Settings > Privacy & Security (the installer prints its path). A Homebrew upgrade
  moves the binary, so the grant may need switching on again.
- **New dials time out while another connection is open**: two tailcat clients share a client
  key (for example a `tether ping` or another tool using the same key file next to a shared
  connection); make a pool with `tether keygen <target> --keys 4` and add the new nodekeys to
  the installer's `--client-nodekey` list.
- **scp fails with an SFTP error**: tailcat has no SFTP; `tether scp` passes `-O`.

## Uninstall

The agent can remove everything itself (its connection drops halfway, which is expected), or
you can run the installer's `uninstall`. The desktop driver goes first, with
`scripts/tether desktop <target> uninstall` on the agent's side.

```bash
scripts/install-linux.sh uninstall
scripts/install-macos.sh uninstall
```

```powershell
powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 uninstall
```

It removes the service, the privilege grant, the stay-awake change, the saved key and the
`agent-tether` folder, and writes `~/agent-tether-uninstall.log`. tailcat itself stays
installed (`brew uninstall tailcat`, `scoop uninstall tailcat`, or your package manager).

Manual removal without the scripts:

```bash
# Linux
systemctl --user disable --now agent-tether
rm -f ~/.config/systemd/user/agent-tether.service
rm -rf ~/.config/agent-tether
sudo rm -f /etc/sudoers.d/agent-tether

# macOS
sudo launchctl bootout system/agent-tether
sudo rm -f /Library/LaunchDaemons/agent-tether.plist /etc/sudoers.d/agent-tether
rm -rf ~/.config/agent-tether
```

```powershell
# Windows, Terminal (Admin)
Unregister-ScheduledTask -TaskName agent-tether -Confirm:$false
Get-Process tailcat -ErrorAction SilentlyContinue | Stop-Process -Force
Remove-Item -Recurse -Force "$env:USERPROFILE\.config\agent-tether"
```

On the agent's side: `scripts/tether forget <dir>`.

## Tests

```bash
tests/test-tether.sh                                              # stubs tailcat/ssh/scp
PATH=/path/to/tailcat-dir:$PATH tests/test-keygen.sh
PATH=/path/to/tailcat-dir:$PATH tests/test-linux-installer.sh   # stubs systemd, touches nothing real
PATH=/path/to/tailcat-dir:$PATH tests/test-macos-installer.sh   # stubs launchd and Homebrew
shellcheck scripts/tether scripts/*.sh tests/*.sh
```

## Credits

- [tailcat](https://github.com/tailscale/tailcat) by Tailscale (BSD-3-Clause), which does all
  the networking.
- [cua-driver](https://github.com/trycua/cua) by Cua AI does the desktop control.

## License

MIT, see [LICENSE](LICENSE).
