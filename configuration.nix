# NixOS system configuration
# Docs: https://search.nixos.org/options  |  man configuration.nix(5)

{
  pkgs,
  lib,
  inputs,
  ...
}:

let
  # ── Location flag ────────────────────────────────────────────────────────────
  # Set to `true`  when running in mainland China:
  #   • primary Nix binary cache → USTC / NJU / TUNA mirrors
  #   • Mihomo transparent proxy (TProxy) service → enabled
  #
  # Set to `false` when outside mainland China:
  #   • primary Nix binary cache → cache.nixos.org (default)
  #   • Mihomo TProxy            → disabled
  inChina = true;

  # ── Package tweaks ───────────────────────────────────────────────────────────

  # Evaluate freegoxing/nur-packages against our pkgs (respects allowUnfree).
  freegoxingNur = import inputs.freegoxing-nur { inherit pkgs; };

  # WeMeet's native Wayland camera preview fails with EGL_NO_SURFACE on X11
  # windows.  Force it through XWayland by making the XWayland wrapper the
  # default `wemeet` binary.
  wemeetXwayland = pkgs.symlinkJoin {
    name = "wemeet-xwayland-default";
    paths = [ pkgs.wemeet ];
    postBuild = ''
      rm "$out/bin/wemeet"
      ln -s "${pkgs.wemeet}/bin/wemeet-xwayland" "$out/bin/wemeet"
    '';
  };

  # Bump idevicerestore past 2026-09-07 to pick up commit 8f209f9 ("Only add
  # vinyl TSS tags if device reports EUICCChipID"), which fixes TSS STATUS=168
  # when restoring/updating devices from Normal mode.
  idevicerestoreLatest = pkgs.idevicerestore.overrideAttrs (
    finalAttrs: prevAttrs: {
      version = "1.0.0-unstable-2026-12-03";
      src = pkgs.fetchFromGitHub {
        owner = "libimobiledevice";
        repo = "idevicerestore";
        rev = "1e04e19a4d3832cfadd3aaaefdba1531fa212b27";
        hash = "sha256-fr2wfjILICcXGp6cWgCcl03AIM9CH+TMQsNICFX1efs=";
      };
    }
  );
in
{
  imports = [
    ./hardware-configuration.nix
    ./luks.nix
    ./aria2.nix
    ./mpv-mvtools.nix
  ];

  # ===========================================================================
  # Nix daemon
  # ===========================================================================

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];

    # When inChina = true: replace the default cache with domestic mirrors so
    # that `nix` commands resolve binaries from USTC / NJU / TUNA instead of
    # the often-blocked cache.nixos.org.
    # When inChina = false: this attribute is simply absent and Nix falls back
    # to its default (cache.nixos.org).
    substituters = lib.mkIf inChina (
      lib.mkForce [
        "https://mirrors.ustc.edu.cn/nix-channels/store"
        "https://mirrors.nju.edu.cn/nix-channels/store"
        "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store"
      ]
    );

    # sfd-nix ships prebuilt sing-box closures on Cachix.
    # cache.nixos.org fills gaps (newer packages the China mirrors may not carry).
    extra-substituters = [
      "https://sfd-nix.cachix.org"
      "https://cache.nixos.org"
    ];
    extra-trusted-public-keys = [
      "sfd-nix.cachix.org-1:SX5EpvFvgFZXgG94/0fX1L+lUWQ90dPq0Ieor7/rDig="
    ];
  };

  # Deduplicate store paths nightly and garbage-collect old generations weekly.
  nix.optimise.automatic = true;
  nix.optimise.dates = [ "00:00" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 3d";
  };

  nixpkgs.config.allowUnfree = true;

  # ===========================================================================
  # Boot
  # ===========================================================================

  # Lanzaboote replaces the systemd-boot module for Secure Boot (signed UKIs).
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.lanzaboote = {
    enable = true;
    pkiBundle = "/var/lib/sbctl";
  };
  boot.loader.efi.canTouchEfiVariables = true;
  # ESP is at /efi, not the default /boot.
  boot.loader.efi.efiSysMountPoint = "/efi";

  boot.blacklistedKernelModules = [ "bitland_mifs_wmi" ];
  boot.kernelPackages = pkgs.linuxPackages_latest;

  # Kernel tunables required for Docker forwarding, QUIC/UDP throughput, and (when inChina) TProxy.
  # NOTE: system.nssModules = [] is intentionally NOT set — it breaks glibc DNS.
  boot.kernel.sysctl = {
    # Needed by Docker networking.
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;

    # Larger UDP socket buffers for QUIC / Hysteria2 / WireGuard (quic-go requests >= 7.5 MB).
    "net.core.rmem_max" = 16777216;
    "net.core.wmem_max" = 16777216;
    "net.core.rmem_default" = 1048576;
    "net.core.wmem_default" = 1048576;
  }
  // lib.optionalAttrs inChina {
    # Required only by Mihomo TProxy.
    "net.ipv4.conf.all.route_localnet" = 1;
    "net.ipv4.conf.default.route_localnet" = 1;
    "net.ipv4.conf.all.rp_filter" = 0;
    "net.ipv4.conf.default.rp_filter" = 0;
  };

  # ===========================================================================
  # Networking
  # ===========================================================================

  networking.hostName = "nixos";
  networking.networkmanager.enable = true;

  # Tailscale VPN
  # Runs with fixed GID 997 so Mihomo's nftables rules can bypass TProxy and DNS
  # hijack by `meta skgid 997`, keeping direct P2P / STUN / DERP connections in China.
  users.groups.tailscale.gid = 997;
  services.tailscale = {
    enable = true;
    openFirewall = true; # open UDP 41641 for direct WireGuard P2P connections
  };
  systemd.services.tailscaled.serviceConfig.Group = "tailscale";

  # Firewall — base rules apply everywhere; TProxy port opened only in China.
  networking.firewall = {
    enable = true;
    checkReversePath = if inChina then false else "loose"; # false for TProxy; loose for Tailscale
    trustedInterfaces = [
      "lo"
      "docker0"
      "waydroid0"
      "tailscale0"
    ];
    allowedTCPPorts = lib.optionals inChina [ 7893 ];
    allowedUDPPorts = lib.optionals inChina [ 7893 ];
  };

  # Apply rp_filter=0 to new interfaces as they appear (Mihomo only).
  services.udev.extraRules = lib.optionalString inChina ''
    ACTION=="add", SUBSYSTEM=="net", RUN+="${pkgs.procps}/bin/sysctl -w net.ipv4.conf.%k.rp_filter=0 net.ipv4.conf.%k.route_localnet=1"
  '';

  # ===========================================================================
  # Locale & time
  # ===========================================================================

  time.timeZone = "Asia/Hong_Kong";
  i18n.defaultLocale = "en_US.UTF-8";

  # ===========================================================================
  # Desktop — GNOME on Wayland (GDM)
  # ===========================================================================

  services.xserver.enable = false; # X11 not needed; Wayland only
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;

  # ===========================================================================
  # Input method — Fcitx5
  # ===========================================================================

  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5.addons = with pkgs; [
      qt6Packages.fcitx5-chinese-addons # Pinyin, Cantonese, etc.
      fcitx5-mozc # Japanese
      fcitx5-rime # Rime engine
      rime-ice # Rime Ice schema (Pinyin / Jyutping)
      rime-data # Base Rime data
    ];
  };

  # ===========================================================================
  # Audio — PipeWire
  # ===========================================================================

  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # jack.enable = true;  # uncomment for JACK applications
  };

  # ===========================================================================
  # Hardware
  # ===========================================================================

  hardware.amdgpu.opencl.enable = true; # GPU compute (OpenCL)
  hardware.graphics.enable32Bit = true; # 32-bit OpenGL/Vulkan for Steam

  # Radeon 680M (Ryzen 7 6800H) is gfx1035 (RDNA 2); override to supported gfx1030
  # target so ROCm / MIGraphX / HIP workloads use prebuilt gfx1030 kernels.
  environment.variables.HSA_OVERRIDE_GFX_VERSION = "10.3.0";

  # ===========================================================================
  # Power management
  # ===========================================================================

  services.power-profiles-daemon.enable = true;

  # ===========================================================================
  # Transparent proxy — Mihomo TProxy + nftables   [inChina only]
  #
  # Traffic flow:
  #   output chain  →  fwmark 1  →  policy route table 100  →  loopback
  #   prerouting chain  →  tproxy  →  Mihomo :7893
  #   dns_hijack chain  →  redirect port 53  →  Mihomo :1053
  #
  # Prerequisite: place your proxy config at /etc/mihomo/config.yaml
  #               (not tracked in git — contains API keys / subscription URLs).
  # ===========================================================================

  # Dedicated system user with a fixed UID so nftables can match by skuid.
  users.users.mihomo = lib.mkIf inChina {
    isSystemUser = true;
    uid = 998;
    group = "mihomo";
  };
  users.groups.mihomo = lib.mkIf inChina { gid = 998; };

  # Grant Mihomo the network capabilities it needs and point it at our config.
  systemd.services.mihomo.serviceConfig = lib.mkIf inChina {
    DynamicUser = lib.mkForce false;
    User = "mihomo";
    Group = "mihomo";
    ReadWritePaths = [ "/var/lib/private/mihomo" ];
    AmbientCapabilities = [
      "CAP_NET_ADMIN"
      "CAP_NET_BIND_SERVICE"
      "CAP_NET_RAW"
    ];
    CapabilityBoundingSet = [
      "CAP_NET_ADMIN"
      "CAP_NET_BIND_SERVICE"
      "CAP_NET_RAW"
    ];
  };

  services.mihomo = lib.mkIf inChina {
    enable = true;
    configFile = "/etc/mihomo/config.yaml";
    webui = pkgs.metacubexd;
    tunMode = true;
  };

  # Offline GeoIP / GeoSite data symlinked into Mihomo's state directory,
  # plus ROCm HIP symlink for tools expecting /opt/rocm/hip.
  systemd.tmpfiles.rules = [
    "L+ /opt/rocm/hip - - - - ${pkgs.rocmPackages.clr}"
  ]
  ++ lib.optionals inChina [
    "z /var/lib/private           0755 root root -"
    "d /var/lib/private/mihomo    0755 998  998  -"
    "L+ /var/lib/private/mihomo/GeoIP.dat   - 998 998 - ${pkgs.v2ray-geoip}/share/v2ray/geoip.dat"
    "L+ /var/lib/private/mihomo/GeoSite.dat - 998 998 - ${pkgs.v2ray-domain-list-community}/share/v2ray/geosite.dat"
  ];

  # nftables ruleset: DNS hijack → TProxy → policy routing.
  networking.nftables.enable = inChina;
  networking.nftables.ruleset = lib.mkIf inChina ''
    table inet mihomo_tproxy {

      # RFC-defined non-routable IPv4 ranges + Tailscale CGNAT (100.64.0.0/10) — bypass proxy.
      set local_ipv4 {
        type ipv4_addr; flags interval
        elements = {
          0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
          172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4
        }
      }

      # RFC-defined non-routable IPv6 ranges — bypass proxy for these.
      set local_ipv6 {
        type ipv6_addr; flags interval
        elements = {
          ::/128, ::1/128, ::ffff:0:0/96, 64:ff9b::/96,
          100::/64, 2001::/32, 2001:20::/28, 2001:db8::/32,
          2002::/16, fc00::/7, fe80::/10, ff00::/8
        }
      }

      # Redirect all DNS (port 53) to Mihomo's DNS listener on :1053.
      # Priority -150 beats Docker's iptables nat chain.
      chain dns_hijack {
        type nat hook output priority -150; policy accept;
        meta skuid 998 return                   # don't redirect Mihomo's own DNS
        meta skgid 997 return                   # don't redirect Tailscale's own DNS (avoid Fake-IP)
        meta mark & 0x80000 == 0x80000 return   # Tailscale bypass-marked sockets
        meta mark 666 return                    # don't redirect already-marked traffic
        meta l4proto { tcp, udp } th dport 53 counter redirect to :1053
      }

      # TProxy: catch local traffic sent back via lo by the policy route.
      chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "tailscale0" return             # never TProxy inbound Tailscale tunnel traffic
        ip  daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return
        iifname "lo" meta nfproto ipv4 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip  to 127.0.0.1:7893 accept
        iifname "lo" meta nfproto ipv6 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip6 to :7893 accept
      }

      # Mark outbound packets so the policy route sends them through lo.
      chain output {
        type route hook output priority mangle; policy accept;
        meta skuid 998 return                   # Mihomo's own traffic — no loop
        meta skgid 997 return                   # Tailscale daemon (WireGuard / STUN / DERP / control) — direct
        meta mark & 0x80000 == 0x80000 return   # Tailscale bypass-marked sockets — direct
        udp sport 41641 return                  # Tailscale WireGuard UDP port — direct
        oifname "tailscale0" return             # Traffic routed over Tailscale tunnel
        meta mark 666 return
        meta l4proto { tcp, udp } th dport 53 return  # DNS handled above
        ip  daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return
        meta l4proto { tcp, udp } counter meta mark set 1 accept
      }
    }
  '';

  # Policy routing: fwmark 1 → table 100 (loopback catch-all), dual-stack.
  systemd.services.mihomo-tproxy-route = lib.mkIf inChina {
    description = "Dual-stack policy routing for Mihomo TProxy";
    after = [
      "network-pre.target"
      "nftables.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "mihomo-route-up" ''
        ${pkgs.iproute2}/bin/ip -4 rule del fwmark 1 table 100 2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -4 rule add fwmark 1 table 100
        ${pkgs.iproute2}/bin/ip -4 route replace local 0.0.0.0/0 dev lo table 100

        ${pkgs.iproute2}/bin/ip -6 rule del fwmark 1 table 100 2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -6 rule add fwmark 1 table 100
        ${pkgs.iproute2}/bin/ip -6 route replace local ::/0 dev lo table 100
      '';
      ExecStop = pkgs.writeShellScript "mihomo-route-down" ''
        ${pkgs.iproute2}/bin/ip -4 rule  del fwmark 1 table 100                2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -4 route del local 0.0.0.0/0 dev lo table 100  2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -6 rule  del fwmark 1 table 100                2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -6 route del local ::/0      dev lo table 100  2>/dev/null || true
      '';
    };
  };

  # ===========================================================================
  # Virtualisation
  # ===========================================================================

  # Docker
  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      ip-forward = true;
      ip-masq = true;
    };
  };
  # Docker injects blocking rules into the raw table on startup; flush them so
  # they don't interfere with Mihomo's TProxy setup (only needed in China).
  systemd.services.docker.postStart = lib.mkIf inChina ''
    ${pkgs.iptables}/bin/iptables  -t raw -F || true
    ${pkgs.iptables}/bin/ip6tables -t raw -F || true
  '';

  # Waydroid (Android on Wayland) — use the nftables-compatible variant.
  virtualisation.waydroid.enable = true;
  virtualisation.waydroid.package = pkgs.waydroid-nftables;

  # libvirt + virt-manager for full VM management.
  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;

  # VirtualBox host (vboxdrv / vboxnetadp / vboxnetflt kernel modules).
  virtualisation.virtualbox.host.enable = false;
  users.extraGroups.vboxusers.members = [ "celia" ];

  # ===========================================================================
  # Users
  # ===========================================================================

  # YubiKey
  security.pam.u2f = {
    enable = true;
    # "sufficient" 表示触摸 YubiKey 成功即直接放行，无需再输密码；未插 Key 时自动回退到密码输入
    control = "sufficient";
    settings = {
      cue = true; # 提示 "Please touch the device."
    };
  };

  security.pam.services = {
    sudo.u2fAuth = true; # sudo 提权
    gdm-password.u2fAuth = true; # GNOME 登录与锁屏
    login.u2fAuth = true; # 可选：TTY 终端登录
    polkit-1.u2fAuth = true; # 可选：GNOME 图形界面弹窗提权（如修改系统设置）
  };

  users.defaultUserShell = pkgs.zsh;
  programs.zsh.enable = true;

  users.users.celia = {
    isNormalUser = true;
    description = "Celia";
    extraGroups = [
      "networkmanager"
      "wheel"
      "libvirtd"
      "docker"
      "video"
      "render"
      "usbmux"
    ];
    packages = with pkgs; [
      # Communication
      telegram-desktop
      discord
      qq
      thunderbird
      wemeetXwayland

      # Web & networking
      chromium
      iperf3
      tor-browser
      aria2
      nexttrace
      cloudflared
      mosh

      # Development
      bun
      codex
      ghostty
      typora
      antigravity-cli
      web-ext

      # Media & files
      foliate
      qbittorrent-enhanced
      viu

      # Utilities
      hyfetch
      resources
      protonplus
      pandoc
      libreoffice
      htop

      # Gaming
      steam
    ];
  };

  # ===========================================================================
  # System packages (available to all users)
  # ===========================================================================

  services.flatpak.enable = true;

  environment.systemPackages = with pkgs; [
    # Editors & shell tools
    vim
    git
    wget
    screen
    unzip
    lsof
    psmisc
    gnumake
    usbutils # provides lsusb

    # Nix tooling
    nil # Nix LSP
    nixfmt # Nix formatter

    # Development languages & runtimes
    go
    gcc
    nodejs
    uv # Python package manager
    python3
    fuse

    # Network / proxy tools
    dig
    dnsmasq

    # Android / iOS tools
    android-tools
    idevicerestoreLatest

    # AI assistants
    goose
    goose-desktop
    antigravity-ide-fhs

    # AppImage support
    appimage-run
    bubblewrap

    # GNOME desktop extras
    adwaita-icon-theme
    gnome-browser-connector
    gnome-tweaks
    gnome-boxes
    orchis-theme
    gnome-software

    # Security
    sbctl
    gpg-tui
    yubikey-manager
    yubikey-agent
    pinentry-curses

    # Commented out: PyTorch with Vulkan backend
    #(python313.withPackages (ps: [ ps.torchWithVulkan ]))

    # ROCm userland (pinned here to prevent nix.gc collection)
    rocmPackages.clr
    rocmPackages.roctracer
    rocmPackages.miopen
    rocmPackages.migraphx
    rocmPackages.rocblas
    rocmPackages.hipblas
    rocmPackages.hipblaslt
    rocmPackages.hipfft
    rocmPackages.hiprand
    rocmPackages.hipsparse
    rocmPackages.hipsparselt
    rocmPackages.hipsolver
    rocmPackages.rocsolver
    rocmPackages.rccl
    rocmPackages.rocm-smi
  ];

  # ===========================================================================
  # Programs
  # ===========================================================================

  programs.gnupg.agent = {
    enable = true;
    pinentryPackage = pkgs.pinentry-curses; # or pkgs.pinentry-qt / pkgs.pinentry-gnome3
    # enableSSHSupport = true; # optional: use gpg-agent for SSH keys
  };

  # Optional: for smartcards / YubiKeys
  services.pcscd.enable = true;

  programs.firefox.enable = true;

  # mpv + VapourSynth MVTools 90Hz optical-flow interpolation + Firefox ff2mpv
  programs.mpv-mvtools = {
    enable = true;
    targetFps = 90;
    ytdlCookiesFromBrowser = "firefox:~/.config/mozilla/firefox";
  };

  programs.vscode = {
    enable = true;
    package = pkgs.vscodium-fhs; # To support extensions
    extensions = with pkgs; [
      vscode-extensions.jnoortheen.nix-ide
      vscode-extensions.ms-vscode-remote.remote-ssh
      vscode-extensions.ms-vscode-remote.remote-ssh-edit
    ];
  };

  # ===========================================================================
  # Services
  # ===========================================================================

  services.printing.enable = true; # CUPS
  services.usbmuxd.enable = true; # iOS USB pairing
  services.fwupd.enable = true; # Firmware updates & GNOME Settings Device Security (HSI)


  # Ollama (local LLM inference) — disabled by default; switch to ollama-cuda
  # or ollama-rocm if your GPU needs a different backend.
  services.ollama = {
    enable = false;
    package = pkgs.ollama-vulkan;
  };

  # ===========================================================================
  # State version — do NOT change after initial install
  # See: https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion
  # ===========================================================================

  system.stateVersion = "26.05";
}
