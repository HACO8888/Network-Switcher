<p align="center"><img src="docs/icon.png" width="112" alt=""></p>
<h1 align="center">Network Switcher</h1>
<p align="center">A macOS menu bar app that keeps restrictive networks usable, and works out for itself when to step in.</p>
<p align="center"><a href="README.md">繁體中文</a> · <b>English</b></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
    <img src="docs/panel-light.png" width="362" alt="The menu bar panel, with status and switches for DNS, relay, WARP and WireGuard">
  </picture>
</p>

Campus and office networks often block more than DNS. Public encrypted DNS gets cut off, VPN domains don't
resolve, and Tailscale can't sign in. Network Switcher uses an SSH server you own as a relay and sends
**only the blocked traffic through it. Everything else stays direct.**

> The app's interface is in Traditional Chinese. The table under [Usage](#usage) translates the labels you need.

## Features

- **Automatic detection.** Checks each network you join and turns the relay on only if it's needed. Known networks are remembered and applied right away.
- **Per-destination routing.** Tests direct, WARP and relay for each destination and picks one that works.
- **Encrypted DNS.** Sends lookups over HTTPS to your own endpoint or a public one.
- **Tailscale just works.** The control plane and every relay node are handled for you.
- **Works alongside Cloudflare WARP.** Switch it from the panel; the exclusion list is kept up to date.
- **Several WireGuard tunnels at once.** Import your config files. System-wide DNS is left alone.
- **NTUT VPN.** Save your student account and use campus-only systems off campus with one switch. Other traffic is unaffected.
- **A readable log.** See what just happened and copy diagnostics in one click.

## Requirements

- macOS 14 or later, on Apple Silicon or Intel
- [Homebrew](https://brew.sh)
- A server outside the network that blocks you: any major Linux, a Windows PC, or a NAS with Docker. The smallest plan is enough (1 vCPU, 512 MB). See [Relay servers](#relay-servers)

Pick a server close to you, since relayed traffic makes the detour through it.

## Install

Open Terminal and paste this line:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HACO8888/Network-Switcher/main/get.sh)"
```

It downloads the latest release, checks its signature and walks you through setup. Run the same line again to
**update**; your settings are kept.

**Manual download:** get the dmg from [Releases](https://github.com/HACO8888/Network-Switcher/releases), open it, then run:

```sh
bash "/Volumes/Network Switcher/quick-install.sh"
```

**From source** (needs the Xcode Command Line Tools):

```sh
git clone https://github.com/HACO8888/Network-Switcher.git
cd Network-Switcher
./quick-install.sh
```

The installer sets up the tools, an SSH key, the server, the config file and the app, one step at a time.
Its prompts are in Traditional Chinese; pressing Return accepts the default. If a step fails, fix the cause
and run it again. Finished steps are skipped.

<details>
<summary>Other options</summary>

```sh
./quick-install.sh root@203.0.113.10            # name the server up front
./quick-install.sh relay@203.0.113.10:2222      # SSH on another port
./quick-install.sh --key ~/.ssh/relay root@…    # use another key (created if missing)
./quick-install.sh --relay-only root@…          # set up the server and config.sh, don't install
```

To do it by hand, run `cp config.example.sh config.sh`, fill it in, then run `./build.sh && sudo ./install.sh`.

</details>

## Relay servers

**Linux:** nothing to prepare; the installer sets it up over SSH. Tested on Debian, Ubuntu, Kali, Fedora, Rocky,
AlmaLinux, CentOS Stream, Oracle Linux, Amazon Linux, openSUSE, Alpine, Arch, Void and Photon OS.

**Docker** (Synology, QNAP, Unraid, TrueNAS and so on):

```sh
docker run -d --name relay --restart unless-stopped -p 2222:22 \
  -v network-switcher-relay:/data \
  -e PUBLIC_KEY="your Mac's public key" \
  ghcr.io/haco8888/network-switcher-relay
```

**Windows** 10 (2004 or later) and 11, in PowerShell run as Administrator:

```powershell
irm https://raw.githubusercontent.com/HACO8888/Network-Switcher/main/server/relay-windows.ps1 -OutFile relay.ps1
powershell -ExecutionPolicy Bypass -File .\relay.ps1
```

It runs the same relay inside WSL, starts at boot and can't see your Windows files. Add `-Remove` to undo everything.

For Docker and Windows, show your Mac's public key with `cat ~/.ssh/id_ed25519.pub` (create one with
`ssh-keygen -t ed25519`), then run `./quick-install.sh relay@SERVER_IP:2222` on the Mac.

## Usage

Click the road sign icon in the menu bar.

| Icon | Meaning |
|---|---|
| Straight arrow | Everything is direct |
| Fork | Blocked destinations use the relay, the rest is direct |
| Turn arrow | All TCP connections use the relay |
| Exclamation mark | Something is wrong; open the panel to see what |
| Wi-Fi with a slash | No network |

| Label | What it does |
|---|---|
| DNS: 牆外的世界 / 原始狀態 | Encrypted DNS / the network's own DNS |
| 跳板: 自動 / 關閉 / 智慧 / 全部 | Relay: automatic / off / blocked destinations only / all TCP |
| 路由 | Routes, and the watch list of sites to test and keep reachable |
| 紀錄 | Log and diagnostics |
| 結束 | Quit |

Leave the relay on 自動 (automatic) for everyday use.

**北科 VPN** (Taipei Tech students) needs `openconnect`: run `brew install openconnect`, then run the installer again. Your account is stored in your keychain, and a
password the school rejects is never sent twice, so your account won't get locked. You can hide the row in its settings.

> The relay has no effect while WARP is on, because traffic goes through WARP. Turn WARP off to use the relay.

## Troubleshooting

Open 紀錄 (Log) in the panel to filter for problems or copy diagnostics. The copied text includes your IP
addresses and network name, so check it before sharing.

| Problem | What to do |
|---|---|
| 助手連不上 (helper unreachable) | Wait a few seconds after installing or updating. If it stays, run `sudo ./install.sh` again |
| 跳板中斷 (relay down) | The panel shows the reason. Check that `ssh user@server` works |
| Pages don't load with encrypted DNS | Switch DNS to 原始狀態, then check that `DOH_URL` in `config.sh` is reachable |

To uninstall, run `sudo ./uninstall.sh`.

## Security

- Changing DNS and routes needs root, so a background helper runs as root. It accepts a fixed set of commands, and only from administrators of this Mac.
- Relayed traffic passes through your server. In automatic and 智慧 mode, that is only what's on the route list.
- Tools that run as root (`sshuttle`, `wireguard-go`, `openconnect`) are copied at install time to a place only an administrator can change, instead of being run from Homebrew. After `brew upgrade`, run the installer again to pick up new versions.
- `config.sh` contains your server's address and is ignored by git.

Follow the rules of the network you're on and the laws that apply to you.

## Development

```sh
./build.sh                  # build
./scripts/test-helper.sh    # test
sudo ./install.sh           # install on this Mac
./package.sh                # make a dmg for release
```

Design notes and the reasoning behind them are in [docs/internals.md](docs/internals.md) (Traditional Chinese).

## License

[MIT](LICENSE). Tools such as [sshuttle](https://github.com/sshuttle/sshuttle) and
[wireguard-go](https://git.zx2c4.com/wireguard-go/) have their own licenses. Homebrew installs them separately; they are not included here.
