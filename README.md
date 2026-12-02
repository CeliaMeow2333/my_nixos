# Celia's NixOS Configuration

A Flake-based NixOS setup running **nixpkgs-unstable** on an x86_64 laptop with an AMD GPU.
It uses GNOME as the desktop environment, Mihomo TProxy for transparent proxying,
Docker/Waydroid/libvirt virtualisation, and a small set of custom packages.

## Repository Layout

```
/etc/nixos/
├── flake.nix                    # Flake inputs & system declaration
├── flake.lock                   # Pinned input revisions
├── configuration.nix            # Main NixOS configuration
└── hardware-configuration.nix   # Auto-generated hardware config (machine-specific)
```

## Prerequisites

- A machine with NixOS installed (or a fresh [minimal ISO](https://nixos.org/download/) boot)
- Nix **Flakes** and the **nix-command** experimental feature enabled
- Internet access (or a configured binary cache)

## Rebuilding on a New Machine

### 1. Boot and partition

Install NixOS normally via the installer or manually. Generate hardware config:

```bash
nixos-generate-config --root /mnt   # during install
# or on a live system:
nixos-generate-config
```

> [!IMPORTANT]
> **Replace** `hardware-configuration.nix` with the one generated for your new hardware.
> The file in this repo is specific to the original machine (AMD CPU, NVMe root at a fixed UUID).

### 2. Clone this repository

```bash
# As root (config lives in /etc/nixos which is owned by root)
git clone https://github.com/CeliaMeow2333/my_nixos.git /etc/nixos
# If /etc/nixos already exists:
cp /etc/nixos/hardware-configuration.nix /tmp/hardware-configuration.nix
rm -rf /etc/nixos
git clone https://github.com/CeliaMeow2333/my_nixos.git /etc/nixos
cp /tmp/hardware-configuration.nix /etc/nixos/hardware-configuration.nix
```

### 3. Adjust machine-specific settings

Open `configuration.nix` and update the values marked below before rebuilding:

| Setting | Location | What to change |
|---|---|---|
| **`inChina`** | top of `let` block | `true` = China mirrors + Mihomo TProxy; `false` = standard cache, no proxy |
| `networking.hostName` | Networking section | Your desired hostname |
| `time.timeZone` | Locale & time section | Your local timezone (e.g. `"Europe/London"`) |
| `users.users."celia"` | Users section | Rename to your username; adjust groups as needed |
| `users.extraGroups.vboxusers.members` | Virtualisation section | Update if you renamed the user |
| `boot.loader.efi.efiSysMountPoint` | Boot section | Change if your ESP is at `/boot` instead of `/efi` |

### 4. Supply the Mihomo config

The Mihomo proxy service expects its config at `/etc/mihomo/config.yaml` (outside this repo —
it typically contains API keys / subscription URLs):

```bash
sudo mkdir -p /etc/mihomo
sudo cp /path/to/your/config.yaml /etc/mihomo/config.yaml
sudo chmod 600 /etc/mihomo/config.yaml
```

If you do not need a proxy, disable Mihomo entirely by removing (or commenting out) the whole
**"Mihomo with TProxy support"** block in `configuration.nix`.

### 5. Build and switch

```bash
sudo nixos-rebuild switch --flake /etc/nixos#nixos
```

On first run this will download substitutes from:
- `https://sfd-nix.cachix.org` — prebuilt sing-box / sfd-nix closures
- `https://cache.nixos.org` — standard NixOS binary cache
- Chinese mirrors (USTC / NJU / TUNA) — faster in mainland China; remove if not needed

> [!TIP]
> Add `--show-trace` and `--verbose` for detailed error output during the first build.

---

## Key Design Decisions

### Desktop: GNOME

GNOME is the sole desktop environment, managed by GDM. X11 is disabled; all rendering goes through Wayland.

### Transparent Proxy: Mihomo TProxy

Mihomo runs as a system service with a fixed UID/GID 998 and intercepts all outbound traffic
via Linux TProxy + nftables + policy routing. The setup has five parts (numbered in
`configuration.nix`):

1. **System user** — dedicated non-root user `mihomo` (UID 998) with net capabilities
2. **Mihomo service** — `services.mihomo` with TUN mode and MetaCubeXD web UI
3. **Kernel / firewall** — IP forwarding, loose reverse-path filtering, nftables rules
4. **Policy routing** — fwmark 1 → table 100 (loopback catch-all) for dual-stack
5. **GeoIP / GeoSite** — offline symlinks into `/var/lib/private/mihomo/`

Ports used: **7893** (TProxy), **1053** (DNS hijack target).

### Virtualisation

| Technology | Purpose |
|---|---|
| Docker | Container runtime; raw-table rules flushed after start to avoid blocking TProxy |
| Waydroid (nftables variant) | Android apps on Wayland |
| libvirt + virt-manager | Full VM management |
| VirtualBox | Alternative VM host |

### Input Method

Fcitx5 with:
- **fcitx5-chinese-addons** — Pinyin, Cantonese, etc.
- **fcitx5-mozc** — Japanese
- **fcitx5-rime + rime-ice + rime-data** — Rime schema (Jyutping / Wubi / etc.)

### Custom Flake Inputs

| Input | URL | Purpose |
|---|---|---|
| `nixpkgs` | `github:NixOS/nixpkgs/nixos-unstable` | Main package set |
| `sfd-nix` | `git+https://forge.asnk.io/sugar/sfd-nix` | sing-box desktop/daemon + prebuilt Cachix cache |
| `nixflake-checker` | `github:CeliaMeow2333/nixflake-update-checker` | Notifies when flake inputs have updates |
| `freegoxing-nur` | `github:freegoxing/nur-packages` | Personal NUR repo providing `lceda-pro` (EasyEDA Pro) |

---

## Maintenance

### Update inputs

```bash
nix flake update          # update all inputs
nix flake update nixpkgs  # update only nixpkgs
sudo nixos-rebuild switch --flake /etc/nixos#nixos
```

### Garbage collection

Runs automatically (weekly, keeping the last 3 days) and nix store optimisation runs nightly at
midnight. To run manually:

```bash
sudo nix-collect-garbage -d   # delete all old generations
sudo nix store optimise        # deduplicate store paths
```

### Logs

A `nixos-rebuild.log` file is kept in this directory for reference (not committed to git by
default — add it to `.gitignore` if desired).

---

## Licence

This configuration is shared for reference. Feel free to adapt it to your own machine.
No warranty is implied; use at your own risk.
