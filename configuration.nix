# NixOS system configuration
# Docs: https://search.nixos.org/options  |  man configuration.nix(5)

{ pkgs, lib, ... }:

let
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
in
{
  imports = [
    ./hardware-configuration.nix
  ];

  # ===========================================================================
  # Nix daemon
  # ===========================================================================

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];

    # Primary substituters — China mirrors for faster downloads in mainland China.
    # Remove or replace these if you are outside China.
    substituters = lib.mkForce [
      "https://mirrors.ustc.edu.cn/nix-channels/store"
      "https://mirrors.nju.edu.cn/nix-channels/store"
      "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store"
    ];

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

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  # ESP is at /efi, not the default /boot.
  boot.loader.efi.efiSysMountPoint = "/efi";

  boot.kernelPackages = pkgs.linuxPackages_latest;

  # ===========================================================================
  # Networking
  # ===========================================================================

  networking.hostName = "nixos";
  networking.networkmanager.enable = true;

  # ===========================================================================
  # Locale & time
  # ===========================================================================

  time.timeZone = "Asia/Hong_Kong";
  i18n.defaultLocale = "en_US.UTF-8";

  # ===========================================================================
  # Desktop — GNOME on Wayland (GDM)
  # ===========================================================================

  services.xserver.enable = false; # X11 not needed; using Wayland only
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
      rime-ice # Rime ice schema (Pinyin / Jyutping)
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

  # ===========================================================================
  # Power management
  # ===========================================================================

  services.power-profiles-daemon.enable = false;
  services.tlp.enable = true;

  # ===========================================================================
  # Transparent proxy — Mihomo (TProxy + nftables)
  #
  # Traffic flow:
  #   output chain  →  fwmark 1  →  policy route table 100  →  loopback
  #   prerouting chain  →  tproxy  →  Mihomo :7893
  #   dns_hijack chain  →  redirect port 53  →  Mihomo :1053
  # ===========================================================================

  # Dedicated system user with a fixed UID so nftables can match by skuid.
  users.users.mihomo = {
    isSystemUser = true;
    uid = 998;
    group = "mihomo";
  };
  users.groups.mihomo.gid = 998;

  # Grant Mihomo the network capabilities it needs and point it at our config.
  systemd.services.mihomo.serviceConfig = {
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

  services.mihomo = {
    enable = true;
    configFile = "/etc/mihomo/config.yaml"; # provide this file separately
    webui = pkgs.metacubexd;
    tunMode = true;
  };

  # Offline GeoIP / GeoSite data symlinked into Mihomo's state directory.
  systemd.tmpfiles.rules = [
    "z /var/lib/private           0755 root root -"
    "d /var/lib/private/mihomo    0755 998  998  -"
    "L+ /var/lib/private/mihomo/GeoIP.dat   - 998 998 - ${pkgs.v2ray-geoip}/share/v2ray/geoip.dat"
    "L+ /var/lib/private/mihomo/GeoSite.dat - 998 998 - ${pkgs.v2ray-domain-list-community}/share/v2ray/geosite.dat"
  ];

  # Kernel tunables required for TProxy + policy routing.
  # system.nssModules = [] is intentionally NOT set here — it breaks glibc DNS.
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
    "net.ipv4.conf.all.route_localnet" = 1;
    "net.ipv4.conf.default.route_localnet" = 1;
    "net.ipv4.conf.all.rp_filter" = 0;
    "net.ipv4.conf.default.rp_filter" = 0;
  };

  # Apply rp_filter=0 to every network interface as it appears.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", RUN+="${pkgs.procps}/bin/sysctl -w net.ipv4.conf.%k.rp_filter=0 net.ipv4.conf.%k.route_localnet=1"
  '';

  # Firewall: allow the TProxy port; trust loopback and virtual interfaces.
  networking.firewall = {
    enable = true;
    checkReversePath = false;
    trustedInterfaces = [
      "lo"
      "docker0"
      "waydroid0"
    ];
    allowedTCPPorts = [ 7893 ];
    allowedUDPPorts = [ 7893 ];
  };

  # nftables ruleset: DNS hijack → TProxy → policy routing.
  networking.nftables.enable = true;
  networking.nftables.ruleset = ''
    table inet mihomo_tproxy {

      # RFC-defined non-routable IPv4 ranges — bypass proxy for these.
      set local_ipv4 {
        type ipv4_addr; flags interval
        elements = {
          0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16,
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
        meta skuid 998 return   # don't redirect Mihomo's own DNS
        meta mark 666 return    # don't redirect already-marked traffic
        meta l4proto { tcp, udp } th dport 53 counter redirect to :1053
      }

      # TProxy: catch local traffic sent back via lo by the policy route.
      chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        ip  daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return
        iifname "lo" meta nfproto ipv4 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip  to 127.0.0.1:7893 accept
        iifname "lo" meta nfproto ipv6 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip6 to :7893 accept
      }

      # Mark outbound packets so the policy route sends them through lo.
      chain output {
        type route hook output priority mangle; policy accept;
        meta skuid 998 return   # Mihomo's own traffic — no loop
        meta mark 666 return
        meta l4proto { tcp, udp } th dport 53 return  # DNS handled above
        ip  daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return
        meta l4proto { tcp, udp } counter meta mark set 1 accept
      }
    }
  '';

  # Policy routing: fwmark 1 → table 100 (loopback catch-all), dual-stack.
  systemd.services.mihomo-tproxy-route = {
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
        ${pkgs.iproute2}/bin/ip -4 rule  del fwmark 1 table 100            2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -4 route del local 0.0.0.0/0 dev lo table 100 2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -6 rule  del fwmark 1 table 100            2>/dev/null || true
        ${pkgs.iproute2}/bin/ip -6 route del local ::/0      dev lo table 100 2>/dev/null || true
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
  # they don't interfere with Mihomo's TProxy setup.
  systemd.services.docker.postStart = ''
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
  virtualisation.virtualbox.host.enable = true;
  users.extraGroups.vboxusers.members = [ "celia" ];

  # ===========================================================================
  # Users
  # ===========================================================================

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
    ];
    packages = with pkgs; [
      # Communication
      telegram-desktop
      discord
      qq
      wechat
      thunderbird
      wemeetXwayland

      # Web & networking
      chromium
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

      # Media & files
      foliate
      qbittorrent-enhanced
      viu

      # Utilities
      hyfetch
      resources
      protonplus
      electrum

      # Gaming
      steam
    ];
  };

  # ===========================================================================
  # System packages (available to all users)
  # ===========================================================================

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

    # Nix tooling
    nil # Nix LSP
    nixfmt # Nix formatter

    # Development languages & runtimes
    go
    gcc
    nodejs
    uv # Python package manager

    # Network / proxy tools
    dig
    dnsmasq

    # Android / iOS tools
    android-tools
    idevicerestore

    # AI assistants
    goose
    goose-desktop
    antigravity-ide-fhs

    # AppImage support
    appimage-run

    # GNOME desktop extras
    adwaita-icon-theme
    gnome-browser-connector
    gnome-tweaks
    gnome-boxes
    orchis-theme

    # Security
    gnupg

    # Commented out: PyTorch with Vulkan backend
    #(python313.withPackages (ps: [ ps.torchWithVulkan ]))

    # Commented out: ROCm userland (pin here to prevent nix.gc collection)
    #rocmPackages.clr
    #rocmPackages.roctracer
    #rocmPackages.miopen
    #rocmPackages.rocblas
    #rocmPackages.hipblas
    #rocmPackages.hipblaslt
    #rocmPackages.hipfft
    #rocmPackages.hiprand
    #rocmPackages.hipsparse
    #rocmPackages.hipsparselt
    #rocmPackages.hipsolver
    #rocmPackages.rocsolver
    #rocmPackages.rccl
    #rocmPackages.rocm-smi
  ];

  # ===========================================================================
  # Programs
  # ===========================================================================

  programs.firefox.enable = true;

  programs.vscode = {
    enable = true;
    package = pkgs.vscodium;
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
