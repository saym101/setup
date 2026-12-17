# 🚀 Debian/Ubuntu Server Setup & Admin Toolkit

*[Читать на русском](README_RU.md)*

A comprehensive, interactive Bash script for configuring and administering a Debian or Ubuntu server — initial setup (hostname, locale, timezone, SSH hardening, users) plus ongoing network, firewall, and MOTD management. Single self-contained file, menu-driven, colored output.

## ✨ Features

### 📦 Software
* Two independently editable package sets — a **recommended** baseline and a separate **diagnostic tools** set (`ethtool`, `mtr-tiny`, `net-tools`, `nmap`, `smartmontools`, `sysstat`, `tcpdump`, `tmux`, `qrencode`, `whois`) — plus an **"install everything"** option combining both lists into one editable prompt. Both are shown before install and editable inline (add/remove packages) without touching the code.
* The 7-Zip package name is resolved automatically (`p7zip-full` on Debian 12/Ubuntu 22.04-24.04, `7zip` starting with Debian 13/newer Ubuntu) — upstream renamed the package between releases, and hardcoding either name broke the whole install on part of the supported versions.
* If `tmux` ends up in the install, the script drops in a ready `/root/.tmux.conf` (mouse, 50k-line history, hostname/clock status bar, vi keybindings) and an idempotent session-autostart block in `/root/.bashrc`, printing a warning with the file paths afterward.

### 🌐 Network
A full network-configuration submenu that never assumes `eth0` and never guesses your setup:
* **Per-interface ownership:** backend selection is independent of Debian/Ubuntu. The script checks networkd's applied file, NetworkManager's active profile UUID, and ifupdown configuration/state. An installed netplan command or active service alone does not establish ownership.
* **Configuration source:** Netplan-generated networkd/NetworkManager profiles lead back to the source Ethernet YAML, including IDs that differ from interface names. ifupdown `source`/`source-directory` includes are followed and the discovered file is edited. Native networkd uses the applied file's basename and preserves IPv6 and unrelated settings when changing IPv4.
* **Conflicts:** ownership is checked again before writing settings. Multiple confirmed owners of one interface block the change; an inactive alternative ifupdown configuration is reported as a warning. Configurations are not deleted and managers are not switched automatically.
* **Detection limits:** validating Netplan source YAML requires `python3` and `python3-yaml` (normal Netplan dependencies). Ethernet definitions must match an individual interface. Shared networkd files without exact `Name=interface`, native networkd drop-ins, separate `[Route]`/`[Address]` sections during IPv4 changes, and ambiguous configuration sources are not rewritten automatically; the reason is displayed.
* Startup displays the OS from `/etc/os-release` and warns about releases outside the target list. OS detection does not choose the network backend. Isolated checks: `bash tests/network-backend.sh setup.sh` (requires Python with PyYAML).
* Static IPv4 / DHCP toggle, gateway, multi-server DNS (add/edit/remove), IPv6 (SLAAC/DHCPv6/static/disable), static routes (deletion hides kernel routes and warns separately about the default route; an added runtime route lasts until reboot), MTU, MAC address change (specific or random), DHCP client-id normalization, per-interface up/down, and a network service restart. MTU and MAC changes persist in netplan, NetworkManager, systemd-networkd and ifupdown configs.
* **Gateway-only change:** a dedicated menu item changes just the gateway — IPv4, CIDR and DNS are taken from the current configuration and not asked again. A missing gateway (e.g. the installer never wrote one) is highlighted in the menu header and with a warning.
* **DNS changes only apply to static IPv4:** on DHCP the address and DNS come from the DHCP server, so the script refuses to change DNS and tells you to switch to static first (previously "change DNS" silently turned a DHCP interface static). On static interfaces DNS survives reboots and is registered via `resolvectl` on systemd-resolved systems.
* **IPv6 works on every backend:** disabling survives reboots and isn't reverted by the network service (persisted via `/etc/sysctl.d` plus `nmcli ipv6.method`, a netplan override, `systemd-networkd`); static IPv6 is written for netplan (`accept-ra: false`), NetworkManager, `systemd-networkd` (`Address=`/`Gateway=`, `DHCP=ipv4`, `IPv6AcceptRA=false`) and ifupdown (`iface <iface> inet6 static`), while enabling/disabling on ifupdown writes or removes that stanza.
* **DHCP client-id normalization:** cloud-init/Proxmox images send a DUID instead of the plain MAC to the DHCP server by default (showing up as a long hex string in your router's lease table) — this menu item forces the client-id back to the MAC for any backend.
* Full diagnostics submenu: `ip addr/link/route`, gateway/DNS checks, ping, open local ports, active connections, remote TCP port check.
* Hostname configuration lives here.
* **Safety net:** in an interactive terminal Netplan changes apply via `netplan try` (automatic rollback if not confirmed within 120s). Acceptance is detected from the actual output (`Configuration accepted`) and by verifying the applied configuration, because `netplan try` exits with code 0 even when it reverts and reverts instantly without a TTY; outside a terminal the script uses `netplan apply` and verifies the result. On rollback/failure every yaml file is restored from the backup, and cloud-init network management is disabled. Other backends get a confirmation window plus a detached watchdog (`setsid`) that reverts the change even if the SSH session drops (SIGHUP). Any change to IP/gateway/interface state over an active SSH session shows an explicit warning before it's applied. The DNS menu's "restore previous settings" item restores the last snapshot for netplan as well as ifupdown/networkd.
* **Menu UX:** menus no longer clear the screen, so network info, listening ports and UFW rules stay visible after returning from a submenu; empty input or Ctrl-D in any menu goes one step back (exits from the main menu), and UFW rule submenus show the current numbered rules in their header.

### 🌍 NTP
Timezone and `chrony` (NTP) configuration share one submenu. Item 4 shows the time, timezone, configured `server`/`pool`/`peer` directives with options (`chronyd -p`, expanding `include`/`confdir`), `sourcedir` directories, and a separate list of current `chronyc sources`.

All `apt-get` calls wait for the dpkg lock for up to 180 seconds (`DPkg::Lock::Timeout`), so installs don't fail when `apt-daily`/`unattended-upgrades` still holds the lock on a fresh system.

### 🔒 Hardened SSH

Main menu item 5 manages root SSH access:

| Item | Action |
|---|---|
| 1 | Generate a new ed25519 pair, authorize it and prepare PPK when available |
| 2 | Verify/repair existing key authentication without generating another pair |
| 3 | List authorized key fingerprints/comments and revoke a selected key |
| 4 | Enable root password login while retaining all keys |
| 5 | Use your own pair by pasting one complete OpenSSH public-key line |
| 0 | Back |

* Paste the complete `.pub` line or PuTTYgen OpenSSH public-key text: `ssh-rsa AAAA... comment`, `ssh-ed25519 AAAA...`, etc., **without abbreviating it**. Private keys, PEM and PPK inputs are rejected; your private key stays on your computer.
* Imports are validated by `ssh-keygen`. SHA256 fingerprint deduplication prevents a different comment from adding the same key again and preserves existing restrictions.
* Each new pair has a separate `/root/.ssh/<hostname>-<timestamp>-<suffix>/id_ed25519` path. Generating twice within one second never overwrites old files or revokes earlier keys.
* Private content is displayed only directly on the interactive terminal, bypassing `--log`/redirection. Without a terminal, SFTP download paths are shown. After copying, only the new pair's private files can be removed from the server; its public key remains authorized.
* The menu manages `/root/.ssh/authorized_keys`. Each existing-list update creates a unique `authorized_keys.bak_<timestamp>_<suffix>` and prints its path. Revocation removes every entry for the selected key, including duplicates, while preserving other keys and comments. Key-pair files are not deleted. CAs/AuthorizedKeysCommand and other authorization sources are outside this menu's scope.
* The last key cannot be revoked with password login disabled. First enable it with item 4, verify a **separate new root password login**, then confirm revocation. Set an unlocked root password with `passwd root` first if necessary.
* To rotate a key, generate/import the replacement, verify a new login with it, and only then revoke the old key. The old key remains usable until revoked; reimport its public part to restore access.
* Password authentication is disabled only after confirming a separate key login. Key mode uses `PermitRootLogin prohibit-password` and `AuthenticationMethods publickey`, disabling passwords/keyboard-interactive. Item 4 enables passwords plus keys (`AuthenticationMethods any`) while retaining keyboard-interactive disabled. MFA is not automatically downgraded. On OpenSSH < 8.7 (Ubuntu 20.04) the script uses `ChallengeResponseAuthentication` instead of the unsupported `KbdInteractiveAuthentication`.
* Managed policy is `/etc/ssh/sshd_config.setup-key-auth`, included first. Checks cover `sshd -t`, global settings and the current root Match context; other contexts may differ. Applying policy reloads the service without recreating `ssh.socket`, with configuration rollback on failure. Custom `-f`/`-o` arguments require manual review.
* Checks: `bash tests/ssh-auth.sh setup.sh` and `bash tests/ssh-keys.sh setup.sh`. Real temporary RSA/Ed25519 keys are used; the SSH service is simulated. Always verify a new connection before closing the working session.

* **SSH port change** goes through a full safety pipeline: validates the new port, checks nothing else is already listening on it, backs up `sshd_config`, test-loads the new config with `sshd -T`, only restarts SSH if that test passes, and automatically restores the backup on any failure. If UFW is active, it offers to open the new port before the change takes effect.
* When `ssh.socket` is active, the script reads the port from the socket and writes a `ListenStream=` drop-in, runs `daemon-reload` and recreates the socket and service; standalone `ssh.service` mode is preserved. Success requires an actual SSH listener verified with `ss`; on failure the script attempts configuration rollback and checks the restored port. Verify external access in a separate SSH session; provider firewall rules are not checked automatically.
* Run isolated regression checks without touching real services: `bash tests/ssh-port.sh setup.sh`.
* The script tracks the **configured** SSH port separately from the port your **current session** is actually using, and warns whenever they diverge (e.g. right after a port change) — so a stale session doesn't trick you into locking yourself out.

### 🧱 UFW (Firewall)
Rebuilt as a full firewall-management console: service control, rule viewing, quick port/protocol rules, IP & subnet rules (including source→port), numbered rule deletion, interface rules, outgoing rules, routed/forward rules, a dedicated SSH-protection menu (allow current port, restrict to an IP/subnet, `ufw limit`), application profiles, logging levels, default policies, an advanced rule builder with a plain-English preview before anything is applied, and rule backup/restore.
* Enabling UFW always guarantees the **configured** SSH port has an allow rule first; the check also looks at `ufw show added`, so it works while UFW is disabled.
* Deleting or denying anything touching your SSH port, session port, or current client IP requires typing `YES` to confirm.
* Routed rules, `interface -> interface` shortcuts and the advanced rule builder emit arguments in the order `ufw` accepts (`in on`/`out on` before `from`/`to`).

### 👤 User Management
Add new sudo users with automatic SSH key deployment and credentials logging. The password is set right away (no forced password change at first login), so password and key logins work immediately; the user should still change the temporary password with `passwd` after the first login.

### 🛡 Fail2Ban
Protect SSH, Web, and Mail services from brute-force attacks with automatic port-conflict checking. The SSH jail always follows whatever port is currently configured — including a port you just changed in the same session.

CommuniGate Pro has a dedicated setup path for WebAdmin (HTTPA, default port `8010`), Webmail (HTTPU, default port `8100`), and custom ports. In **Manage Fail2Ban → Check CommuniGate settings**, the script shows each jail's configuration file, enabled state, port, filter, backend, configured log path, and Fail2Ban's currently monitored log files. It flags when today's `/var/CommuniGate/SystemLogs/YYYY-MM-DD.log` is missing from the active paths or an older daily log is still being watched. The diagnostic also reports the daily-log watcher service state and whether it is enabled at boot.

### 🖥 Dynamic MOTD
Generates `/etc/update-motd.d/20-server-info`, an ASCII-bordered "server info" panel shown right after SSH login (OpenSSH, PuTTY, MobaXterm — all render it identically):
* Hostname, OS, kernel, uptime · network summary (default interface/IP/gateway) + SSH port · load, memory, disk (`/`) · UFW & Fail2Ban status · date/time — **every line individually toggleable**, with instant preview.
* Colors optional; borders are pure ASCII for maximum terminal compatibility.
* Enable/disable just flips the executable bit — your configuration is never lost. Uninstall removes only the files this module created; other scripts under `/etc/update-motd.d/` (e.g. the stock `10-uname`) are never touched automatically, though you can toggle them from the same menu.
* Local-only: no network calls, no `apt update`, generates in milliseconds.

### 🌐 Integrated Web Stack
This script seamlessly integrates with my custom LAMP/LEMP installer:
* **Project Link:** [saym101/-LAMP-Apache-Angie-PHP-](https://github.com/saym101/-LAMP-Apache-Angie-PHP-)
* **Stack:** Supports Apache, Angie (Nginx fork), and PHP.
* **Verified on test servers:** Debian 12 (Angie + PHP 8.2 + MariaDB), Debian 13 (Angie + PHP 8.4 + MariaDB), Ubuntu 22.04 (Apache + PHP 8.1 + MariaDB, Apache → Angie → Apache switch), Ubuntu 24.04 (Angie + PHP 8.3 + MariaDB, opening ports 80/443 in UFW), Ubuntu 26.10 (Angie + PHP 8.5 + MariaDB). Ubuntu 26.10 has no official Angie repository (`stonking`) yet, so `lamp.sh` 4.1.8 uses the official Angie package for Ubuntu 24.04 (`noble`) and skips the unsupported `ondrej/php` PPA so `apt update` is not broken. On Ubuntu 26.10 MariaDB 11.8 no longer ships the `mysql` symlink: `lamp.sh` 4.1.8 selects the `mariadb` client itself, and `setup.sh` also exports a `mysql` → `mariadb` wrapper for compatibility with older `lamp.sh` versions.

---

## 🚀 Quick Start

> **Warning:** This script must be run as **root** or with **sudo** privileges.

1.  **Download the script:**
    ```bash
    wget -O setup.sh https://raw.githubusercontent.com/saym101/setup/main/setup.sh
    ```

2.  **Make it executable:**
    ```bash
    chmod +x setup.sh
    ```

3.  **Run it:**
    ```bash
    ./setup.sh
    ```

---

## 🛠 Usage Details

### Logging
Off by default. Private key material (e.g. the PPK dump during SSH key setup) is printed to the screen, so a full transcript could leak a private key onto disk. Enable it only when debugging the script itself:
```bash
./setup.sh --log
```
This writes `setup_YYYY-MM-DD.log` (mode 600) in the current directory. Delete it once you're done.

### Backups
For each config at most three copies are kept: the oldest one (the default config as it was before the first change) and the two most recent copies of previous changes. Older middle copies are pruned automatically. The same limit applies to netplan snapshots (`/root/.setup_backups/netplan_*`) and UFW backups (`/root/.setup_backups/ufw/*`).

### User Creation
When adding a new user, the script generates a temporary file in the `./login` directory containing the username, password, and paths to SSH keys. **Remember to download these and delete the file from the server!**

### ⚠ Leftover Secrets — Read This
The script generates unencrypted (no passphrase) private SSH keys and, for new users, prints a plaintext password — both end up on disk:

* **SSH keys (root):** the `.ppk` file is printed to the screen for you to copy, and the script offers to delete it afterward — but the *original* OpenSSH private key (`~/.ssh/<hostname>-<date>`) is **not** deleted automatically and stays on the server.
* **Add user:** the credentials file in `./login/<user>_temp_<date>.txt` contains the plaintext password *and* points at an unencrypted private key under `/home/<user>/.ssh/`. Neither is removed automatically.

Once you've copied a key/password to your own machine, **delete the server-side copy** — a private key that grants access to a server is not useful sitting unencrypted on that same server; it's just extra blast radius if the server is ever compromised.

### Security First
The script encourages best practices and actively resists SSH lockouts:
* Enforcing `prohibit-password` for Root via SSH.
* Suggesting non-standard SSH ports.
* Setting up Fail2Ban jails with long ban times (10h).
* Every network, SSH-port, and UFW change that could plausibly cut off your current session shows an explicit warning and asks for confirmation before it's applied — the script never silently performs an action likely to break SSH access.

---

## 📋 Requirements
* **OS:** Debian 12 (Bookworm) / 13 (Trixie), Ubuntu 20.04 / 22.04 / 24.04 LTS, 25.04, 25.10, 26.04 LTS, 26.10. Other versions are untested — their support has either already ended or is about to.
* **Privileges:** Root access
* Network module auto-detects whatever backend is installed (Netplan / NetworkManager / systemd-networkd / ifupdown) — no extra packages required beyond what your OS already ships with.

---

## 🧩 Development

Sources are split into `src/*.sh` modules; the published `setup.sh` is built from them:

```bash
./build.sh          # rebuild setup.sh from src/*.sh
./build.sh --check  # verify setup.sh matches src/*.sh (for CI)
```

Edit only files under `src/`, then run `./build.sh`. The result is still a single self-contained file, so the one-line `wget .../setup.sh` install is unchanged.
