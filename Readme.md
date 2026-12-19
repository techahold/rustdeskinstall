# RustDesk Server OSS for Linux

Run your own [RustDesk](https://rustdesk.com/) ID and relay services on a Linux host with systemd. Start with a single Bash script, then connect your devices manually or generate installers for Windows, Linux, and macOS.

**[Install](#install)** · **[Firewall](#firewall)** · **[Connect clients](#connect-clients)** · **[Update](#update)** · **[Operations](#operations)** · **[Options](#options)**

| Server architecture | RustDesk Server | Client download page |
| --- | --- | --- |
| x86-64 and ARM64 | Supported | Optional, requires systemd 236 or later |
| 32-bit ARMv7 hard-float | Supported | Skipped, even with `--install-http` |

The scripts detect Debian and Ubuntu (APT), RHEL and CentOS (DNF or YUM), Arch Linux (pacman), and compatible derivatives through `/etc/os-release`. You need Bash, a running systemd instance, root access or `sudo`, and access to GitHub and your package repositories.

## Install

**1. Download the installer.** Open [install.sh](./install.sh) and select **Download raw file**. Review the file before running it. If you are testing a fork or pull request, use the file from that branch.

<details>
<summary>Download from the upstream master branch in a terminal</summary>

Run this in an empty directory. The upstream branch only includes changes that have been merged.

```bash
curl -fL https://raw.githubusercontent.com/techahold/rustdeskinstall/master/install.sh -o install.sh
```

</details>

**2. Choose how to install.** For interactive setup, run the following command.

```bash
sudo bash install.sh
```

Enter a DNS name or IP address that both devices can reach. Press Enter to look up your public IPv4 address through `api.ipify.org`. The optional download page defaults to **No**.

<details>
<summary>Unattended installation</summary>

Replace `desk.example.com` with your server address. To install only the ID and relay services, run this command.

```bash
sudo bash install.sh --resolvedns desk.example.com --skip-http
```

To include the [client download page](#preconfigured-installers), use this command instead.

```bash
sudo bash install.sh --resolvedns desk.example.com --install-http
```

</details>

> [!NOTE]
> The installer can change host-wide network settings. Add `--no-tune-network` to skip this step. It leaves firewall rules unchanged unless you pass `--ufw`.

**3. Check both services.** Each line should say `active`. Save the **ID server** and **RustDesk public key** printed by the installer.

```bash
systemctl is-active rustdesksignal.service rustdeskrelay.service
```

## Firewall

Allow the required traffic at the host firewall and any provider firewall or NAT gateway. Keep your existing SSH access rule, including its actual port.

| Inbound port | Purpose | When to allow it |
| --- | --- | --- |
| TCP 21115 | NAT type test | Native clients |
| TCP and UDP 21116 | ID registration and connection setup | Native clients |
| TCP 21117 | Relay traffic | Native clients |
| TCP 21118–21119 | WebSocket connections | Web client only, from a trusted reverse proxy |
| TCP 8000 | Client installer downloads over HTTP | Optional, restrict to trusted sources |

For an [active UFW firewall](https://documentation.ubuntu.com/server/how-to/security/firewalls/), these rules cover native clients.

```bash
sudo ufw allow 21115:21117/tcp
sudo ufw allow 21116/udp
sudo ufw status verbose
```

The installer's `--ufw` option adds the native rules and also opens TCP 8000 when it sets up downloads. To keep downloads private, use the native rules above and omit `--ufw`. Configure firewalld and provider rules separately. See the [RustDesk port guide](https://rustdesk.com/docs/en/self-host/rustdesk-server-oss/install/) for web client requirements.

## Connect clients

### Manual setup

On both devices, open **Settings → Network → ID/Relay server** in RustDesk. Enter the **ID server** and **Key** from the installation output. With the default OSS setup, leave **Relay server** and **API server** blank. See [RustDesk client configuration](https://rustdesk.com/docs/en/self-host/client-configuration/).

To retrieve the public key on a fresh installation, run the following on the server.

```bash
sudo cat /var/lib/rustdesk/id_ed25519.pub
```

Older installations may keep this file in `/opt/rustdesk/`. Share only the `.pub` file. Keep `id_ed25519` private.

### Preconfigured installers

The optional page serves three scripts with this server's address and public key. Each script reuses a detected RustDesk installation or installs a [pinned client release](https://github.com/rustdesk/rustdesk/releases/tag/1.5.5), then applies the server settings.

An active legacy `gohttpserver` keeps its existing files and credentials. The installer skips the new page in that case. Using `--skip-http` also leaves an existing service running.

> [!WARNING]
> The page listens on all IPv4 interfaces on TCP 8000. [HTTP Basic authentication](https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/Authentication) leaves credentials and downloads unencrypted. Restrict inbound access and use HTTPS or an SSH tunnel before running downloaded scripts.

**On the server**, read the credentials for the new download service.

```bash
sudo cat /etc/rustdesk-client-downloads.credential
```

**On your computer**, replace the SSH destination below with your usual login. If you use a custom SSH port, add `-p PORT` after `ssh`. Keep the [tunnel](https://man.openbsd.org/ssh.1) open while downloading.

```bash
ssh -N -L 127.0.0.1:18000:127.0.0.1:8000 admin@desk.example.com
```

Open `http://127.0.0.1:18000/`, sign in, and download the script for your device. Review it and run it from the download directory.

| Client | Packages or processors | Run |
| --- | --- | --- |
| Windows | x86-64, ARM64 | `.\install-windows.ps1` in PowerShell as Administrator |
| Linux | DEB, RPM, Arch packages | `bash install-linux.sh` with `curl` installed |
| macOS | Intel, Apple Silicon | `bash install-macos.sh` as the signed-in user |

The Linux script supports x86-64 for all three package formats, ARM64 for DEB and RPM, and RISC-V 64 for DEB.

### macOS permissions for incoming connections

When you run the installer in Terminal, it launches RustDesk and opens the privacy settings in sequence. macOS requires you to approve access for **RustDesk**.

1. Enable RustDesk under [Screen & System Audio Recording](https://support.apple.com/guide/mac-help/mchld6aa7d23/mac) (called **Screen Recording** on older Macs). Choose **Quit & Reopen** if prompted.
2. Return to Terminal and press **Return**. The script opens [Accessibility](https://support.apple.com/guide/mac-help/mh43185/mac). Enable RustDesk to allow keyboard and mouse control.

If a pane does not open, go to **System Settings → Privacy & Security**. If RustDesk is missing from the list, use **Configure** in RustDesk or click **+** to add `/Applications/RustDesk.app`. Leave existing approvals enabled.

Noninteractive runs skip the guided steps. To reopen them later without reinstalling RustDesk or changing its server settings, run `bash install-macos.sh --permissions-only` from the download directory.

## Update

Download [update.sh](./update.sh) from the same branch as the installer. It runs independently.

> [!IMPORTANT]
> Older versions of `update.sh` can ignore flags and start an update immediately. Open the file in a text editor and confirm it handles `--check` before you run it.

Check the latest stable release without changing the installation.

```bash
sudo bash update.sh --check
```

The check downloads the archive, verifies its SHA-256 digest, and compares all three binaries. It reports missing dependencies without installing them. If the files match, no restart is needed.

**Replacing binaries interrupts active relay connections.** During your maintenance window, run the update and check the services.

```bash
sudo bash update.sh
systemctl is-active rustdesksignal.service rustdeskrelay.service
```

The updater refuses downgrades. It stops both services before backing up the binaries, keys, and SQLite files under `/var/backups/rustdesk-*`. It then replaces the binaries, checks service readiness and key continuity, and attempts rollback if activation fails. Protect the backup because it contains the private key.

The updater leaves service definitions, client downloads, firewall rules, and network settings unchanged. In-place updates require running services, root-controlled binaries, and a recognized local data layout. If the updater rejects a customized or user-owned installation, inspect the service paths and ownership before migrating.

## Operations

| Component | Fresh installation |
| --- | --- |
| ID server (`hbbs`) | `rustdesksignal.service` |
| Relay (`hbbr`) | `rustdeskrelay.service` |
| Optional download page | `rustdesk-client-downloads.service` |
| Server binaries | `/opt/rustdesk/` |
| Keys and SQLite database | `/var/lib/rustdesk/` |
| Installer-managed network settings, when applied | `/etc/sysctl.d/90-rustdesk-network.conf` |

Inspect service status, recent logs, and the actual data directory.

```bash
sudo systemctl status rustdesksignal.service rustdeskrelay.service
sudo journalctl -u rustdesksignal.service -u rustdeskrelay.service -n 100 --no-pager
systemctl show rustdesksignal.service -p WorkingDirectory
```

To restart both services during a maintenance window, run `sudo systemctl restart rustdesksignal.service rustdeskrelay.service`.

## Options

| Option | Script | Effect |
| --- | --- | --- |
| `-d, --resolvedns HOST` | Install | Set the DNS name or IP address used by clients. |
| `-i, --resolveip` | Install | Look up the public IPv4 address instead of supplying a host. |
| `--install-http` | Install | Set up the optional client download page. |
| `-n, --skip-http` | Install | Skip download page setup. |
| `--ufw` | Install | Add rules to an already active UFW configuration. |
| `--no-tune-network` | Install | Skip receive buffer, BBR, and `fq` adjustments. |
| `--check` | Update | Compare the verified release without applying it. |
| `--version X.Y.Z` | Both | Select a specific stable server release. |
| `--no-sudo` | Both | Require an existing root session. |
| `-h, --help` | Both | Print command-line help. |

## Support and license

[**RustDesk documentation**](https://rustdesk.com/docs/en/self-host/) · [**Server releases**](https://github.com/rustdesk/rustdesk-server/releases) · [**MIT license**](./LICENSE)

Techahold offers hosting and support for RustDesk OSS and Pro at [hello@techahold.com](mailto:hello@techahold.com). You can also use the project's [Hetzner Cloud referral link](https://hetzner.cloud/?ref=p6iUr7jEXmoB) to try a VPS.
