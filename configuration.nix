# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{ pkgs, lib, ... }:

let
  # `services.desktopManager.gnome` and `mate.enableWaylandSession` both set
  # environment.sessionVariables.NIX_GSETTINGS_OVERRIDES_DIR at the same
  # priority, so nixpkgs aborts evaluation with "conflicting definition
  # values". Merge both override directories into a single schema dir instead:
  # GDM then offers GNOME and MATE (Wayfire) sessions and neither desktop
  # loses its default settings.
  gsettingsOverrides =
    pkgs.runCommand "nixos-gsettings-overrides-merged"
      {
        nativeBuildInputs = [ pkgs.glib.dev ];
        preferLocalBuild = true;
      }
      ''
        schema_dir="$out/share/gsettings-schemas/nixos-gsettings-overrides/glib-2.0/schemas"
        mkdir -p "$schema_dir"

        for src in \
          ${pkgs.gnome.nixos-gsettings-overrides}/share/gsettings-schemas/nixos-gsettings-overrides/glib-2.0/schemas \
          ${pkgs.mate-gsettings-overrides}/share/gsettings-schemas/nixos-gsettings-overrides/glib-2.0/schemas
        do
          if [ -d "$src" ]; then
            find "$src" -maxdepth 1 -type f \( -name '*.xml' -o -name '*.gschema.override' \) \
              -exec cp -f {} "$schema_dir"/ \;
          fi
        done

        ${pkgs.glib.dev}/bin/glib-compile-schemas --strict "$schema_dir"
      '';

  # Compiz is the window manager for the MATE X11 session (see the dconf default
  # below). The `compiz` flake input is pinned against nixos-23.11 while this
  # system runs nixpkgs-unstable, so three things have to be repaired here:
  #   * glibmm was split up per ABI; Compiz asks pkg-config for `glibmm-2.4`,
  #     which the `glibmm` alias no longer provides, hence `glibmm_2_4`.
  #   * protobuf >= 22 (abseil-based) no longer compiles Compiz's generated
  #     proto2 code, so pin the last 3.x release.
  #   * GCC 15 turns `-Wincompatible-pointer-types` into an error, and the Gtk
  #     decorator declares its destroy callbacks in K&R style (`f ()`); give
  #     them their real `decor_frame_t *` signature.
  compiz =
    (pkgs.compiz.override {
      glibmm = pkgs.glibmm_2_4;
      protobuf = pkgs.protobuf_21;
    }).overrideAttrs
      (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace gtk/window-decorator/gtk-window-decorator.h \
            --replace-fail 'destroy_normal_frame ();' 'destroy_normal_frame (decor_frame_t *frame);' \
            --replace-fail 'destroy_bare_frame ();' 'destroy_bare_frame (decor_frame_t *frame);' \
            --replace-fail 'destroy_switcher_frame ();' 'destroy_switcher_frame (decor_frame_t *frame);'
        '';
      });

  # WeMeet opens the camera correctly, but its native Wayland camera preview
  # repeatedly fails in libxcast with EGL_NO_SURFACE when handed an X11 window.
  # Nixpkgs already provides a wrapper that forces Qt/X11 (XWayland); use it as
  # the default launcher while keeping the rest of the package unchanged.
  wemeetXwayland = pkgs.symlinkJoin {
    name = "wemeet-xwayland-default";
    paths = [ pkgs.wemeet ];
    postBuild = ''
      rm "$out/bin/wemeet"
      ln -s "${pkgs.wemeet}/bin/wemeet-xwayland" "$out/bin/wemeet"
    '';
  };

  acpiraDesktop = pkgs.appimageTools.wrapType2 {
    pname = "acpira";
    version = "2.1.5";
    src = pkgs.fetchurl {
      url = "https://github.com/hotic/acpira/releases/download/v2.1.5/Acpira_2.1.5_amd64.AppImage";
      hash = "sha256-kPLZWY1/ScqaZ7TXLj5HhFmN0xFc37rTcrFA6Ol7amw=";
    };
  };
in
{
  nixpkgs.config.allowUnfree = true;
  nix.settings.substituters = lib.mkForce [
    # China Optimize
    "https://mirrors.ustc.edu.cn/nix-channels/store"
    "https://mirrors.nju.edu.cn/nix-channels/store"
    "https://mirrors.tuna.tsinghua.edu.cn/nix-channels/store"
  ];
  # sfd-nix advertises prebuilt sing-box desktop/daemon closures on Cachix (see
  # its README). cache.nixos.org is appended as well because the mkForce'd
  # China mirrors above lack newer packages (e.g. nodejs-26.7, electron-43.4)
  # that sfd-nix pins, and building those from source is very slow.
  nix.settings.extra-substituters = [
    "https://sfd-nix.cachix.org"
    "https://cache.nixos.org"
  ];
  nix.settings.extra-trusted-public-keys = [
    "sfd-nix.cachix.org-1:SX5EpvFvgFZXgG94/0fX1L+lUWQ90dPq0Ieor7/rDig="
  ];

  # MATE's Wayland desktop file claims that the session registers itself with
  # GDM, but mate-wayland.sh starts Wayfire without doing so. Register first
  # only when GDM actually owns its bus name: LightDM and manual launches do not
  # have this service, and must not fail before Wayfire gets a chance to start.
  nixpkgs.overlays = [
    (import ./overlays/mate-desktop-1.29.nix)
    (final: prev: {
      mate-wayland-session = prev.mate-wayland-session.overrideAttrs (old: {
        postInstall = (old.postInstall or "") + ''
          substituteInPlace $out/bin/mate-wayland.sh \
            --replace-fail \
              '#See if we have already configured the session or not' \
              '# GDM needs the session to register before Wayfire starts, while
          # LightDM and manual launches have no such D-Bus service.
          gdm_owner=$(${final.glib}/bin/gdbus call --system \
            --dest org.freedesktop.DBus \
            --object-path /org/freedesktop/DBus \
            --method org.freedesktop.DBus.NameHasOwner \
            org.gnome.DisplayManager 2>/dev/null || true)
          if [ "$gdm_owner" = "(true,)" ]; then
            ${final.glib}/bin/gdbus call --system \
              --dest org.gnome.DisplayManager \
              --object-path /org/gnome/DisplayManager/Manager \
              --method org.gnome.DisplayManager.Manager.RegisterSession \
              >/dev/null || exit 1
            ${final.glib}/bin/gdbus call --system \
              --dest org.gnome.DisplayManager \
              --object-path /org/gnome/DisplayManager/Manager \
              --method org.gnome.DisplayManager.Manager.RegisterDisplay \
              >/dev/null || exit 1
          fi

          #See if we have already configured the session or not'
        '';
      });
    })
  ];

  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
  ];

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  # The ESP is mounted at /efi, not /boot. Without this, nixos-rebuild switch
  # fails with "efiSysMountPoint = '/boot' is not a mounted partition".
  boot.loader.efi.efiSysMountPoint = "/efi";

  # Use latest kernel.
  boot.kernelPackages = pkgs.linuxPackages_latest;

  networking.hostName = "nixos"; # Define your hostname.
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Enable networking
  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "Asia/Hong_Kong";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5.addons = with pkgs; [
      qt6Packages.fcitx5-chinese-addons
      fcitx5-mozc
      fcitx5-rime
      rime-ice
      rime-data
    ];
  };

  # Enable the X11 windowing system.
  # You can disable this if you're only using the Wayland session.
  services.xserver.enable = false;

  # Enable the GNOME Desktop Environment.
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;

  # Enable CUPS to print documents.
  services.printing.enable = true;

  # Enable sound with pipewire.
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # If you want to use JACK applications, uncomment this
    # jack.enable = true;
  };

  programs.throne = {
    enable = true;
    tunMode.enable = true;
  };

  # Mihomo with Tproxy supprt start
  
   # 0. 创建一个固定数字 UID (如 998) 的系统用户
  users.users.mihomo = {
    isSystemUser = true;
    uid = 998;
    group = "mihomo";
  };
  users.groups.mihomo = {
    gid = 998;
  };

  # 1. 让 mihomo 服务固定以该 UID 运行
  systemd.services.mihomo.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "mihomo";
    Group = "mihomo";
    ReadWritePaths = [ "/var/lib/private/mihomo" ];AmbientCapabilities = [ "CAP_NET_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_NET_RAW" ];
    CapabilityBoundingSet = [ "CAP_NET_ADMIN" "CAP_NET_BIND_SERVICE" "CAP_NET_RAW" ];
  };

  # 2. 启用 Mihomo 与 Web UI
  services.mihomo = {
    enable = true;
    configFile = "/etc/mihomo/config.yaml";
    webui = pkgs.metacubexd;
    tunMode = true;
  };

  # 3. 启用 nftables 与防火墙放行

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
    # 允许本地回环处理非 127.0.0.0/8 地址（解决源 IP 为 192.168.1.4 与 FakeIP 198.18.x.x 交互时的丢包）
    "net.ipv4.conf.all.route_localnet" = 1;
    "net.ipv4.conf.default.route_localnet" = 1;
    # 彻底关闭反向路径过滤
    "net.ipv4.conf.all.rp_filter" = 0;
    "net.ipv4.conf.default.rp_filter" = 0;
  };

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="net", RUN+="${pkgs.procps}/bin/sysctl -w net.ipv4.conf.%k.rp_filter=0 net.ipv4.conf.%k.route_localnet=1"
  '';
  networking.firewall = {
    enable = true;
    checkReversePath = "loose";
    trustedInterfaces = [ "lo" "docker0" "waydroid0" ];
    allowedTCPPorts = [ 7893 ];
    allowedUDPPorts = [ 7893 ];
  };
  services.nscd.enable = false;
  system.nssModules = lib.mkForce [];

  # 4. 双栈 nftables 规则集（含 TPROXY 与 53 端口 DNS 劫持）
  networking.nftables.enable = true;
  networking.nftables.ruleset = ''
    table inet mihomo_tproxy {
      set local_ipv4 {
        type ipv4_addr
        flags interval
        elements = {
          0.0.0.0/8,
          10.0.0.0/8,
          127.0.0.0/8,
          169.254.0.0/16,
          172.16.0.0/12,
          192.168.0.0/16,
          224.0.0.0/4,
          240.0.0.0/4
        }
      }

      set local_ipv6 {
        type ipv6_addr
        flags interval
        elements = {
          ::/128,
          ::1/128,
          ::ffff:0:0/96,
          64:ff9b::/96,
          100::/64,
          2001::/32,
          2001:20::/28,
          2001:db8::/32,
          2002::/16,
          fc00::/7,
          fe80::/10,
          ff00::/8
        }
      }

      chain dns_hijack {
        type nat hook output priority dstnat; policy accept;
        meta skuid 998 return
        meta mark 666 return
        meta l4proto { tcp, udp } th dport 53 counter redirect to :1053
      }

      chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        # 已匹配本机透明套接字的数据包直接放行（防止回包二次匹配）
        socket transparent 1 meta mark set 1 accept
        ip daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return

        meta nfproto ipv4 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip to :7893 accept
        meta nfproto ipv6 meta l4proto { tcp, udp } meta mark 1 counter tproxy ip6 to :7893 accept
      }


      chain output {
        type route hook output priority mangle; policy accept;
        meta skuid 998 return
        meta mark 666 return
        meta l4proto { tcp, udp } th dport 53 return
        ip daddr @local_ipv4 return
        ip6 daddr @local_ipv6 return
        meta l4proto { tcp, udp } counter meta mark set 1 accept
      }
    }
  '';

  # 5. 配置双栈策略路由服务
  systemd.services.mihomo-tproxy-route = {
    description = "Setup dual-stack policy routing for Mihomo TPROXY";
    after = [
      "network-pre.target"
      "nftables.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "mihomo-route-up" ''
        ${pkgs.iproute2}/bin/ip -4 rule add fwmark 1 table 100
        ${pkgs.iproute2}/bin/ip -4 route add local 0.0.0.0/0 dev lo table 100
        ${pkgs.iproute2}/bin/ip -6 rule add fwmark 1 table 100
        ${pkgs.iproute2}/bin/ip -6 route add local ::/0 dev lo table 100
      '';
      ExecStop = pkgs.writeShellScript "mihomo-route-down" ''
        ${pkgs.iproute2}/bin/ip -4 rule del fwmark 1 table 100 || true
        ${pkgs.iproute2}/bin/ip -4 route del local 0.0.0.0/0 dev lo table 100 || true
        ${pkgs.iproute2}/bin/ip -6 rule del fwmark 1 table 100 || true
        ${pkgs.iproute2}/bin/ip -6 route del local ::/0 dev lo dev lo table 100 || true
      '';
    };
  };

  # 5. 将 nixpkgs 预置的地理数据库软链接到 Mihomo 状态目录
  systemd.tmpfiles.rules = [
    "z /var/lib/private 0755 root root -"
    "d /var/lib/private/mihomo 0755 998 998 -"
    "L+ /var/lib/private/mihomo/GeoIP.dat - 998 998 - ${pkgs.v2ray-geoip}/share/v2ray/geoip.dat"
    "L+ /var/lib/private/mihomo/GeoSite.dat - 998 998 - ${pkgs.v2ray-domain-list-community}/share/v2ray/dlc.dat"
    "d /var/lib/mihomo 0755 998 998 -"
    "L+ /var/lib/mihomo/geoip.dat - 998 998 - ${pkgs.v2ray-geoip}/share/v2ray/geoip.dat"
    "L+ /var/lib/mihomo/geosite.dat - 998 998 - ${pkgs.v2ray-domain-list-community}/share/v2ray/dlc.dat"
    # 同时软链接一个 Country.mmdb 兜底
    "L+ /var/lib/mihomo/Country.mmdb - 998 998 - ${pkgs.dbip-country-lite}/share/dbip/dbip-country-lite.mmdb"
  ];

  # 6. 清除 Docker 与 Waydroid 冲突
  system.activationScripts.cleanIptablesConflict = ''
    ${pkgs.iptables}/bin/iptables -t raw -F 2>/dev/null || true
    ${pkgs.iptables}/bin/ip6tables -t raw -F 2>/dev/null || true
    ${pkgs.iptables}/bin/iptables -t mangle -F 2>/dev/null || true
    ${pkgs.iptables}/bin/ip6tables -t mangle -F 2>/dev/null || true
  '';


  # Mihomo with Tproxy end

  services.ollama = {
    enable = false;
    package = pkgs.ollama-vulkan;
  };

  services.usbmuxd.enable = true;
  programs.zsh.enable = true;
  users.defaultUserShell = pkgs.zsh;

  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      # 允许 Docker 正常使用双栈网络，但不干预主机默认转发策略
      ip-forward = true;
      ip-masq = true;
    };
  };

  # 在每次启动防火墙或 Docker 后，清空 Docker 注入到 raw 表的阻断规则
  systemd.services.docker.postStart = ''
    ${pkgs.iptables}/bin/iptables -t raw -F || true
    ${pkgs.iptables}/bin/ip6tables -t raw -F || true
  '';

  # Enable touchpad support (enabled default in most desktopManager).
  # services.libinput.enable = true;
  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users."celia" = {
    isNormalUser = true;
    description = "celia";
    extraGroups = [
      "networkmanager"
      "wheel"
      "libvirtd"
      "docker"
    ];
    packages = with pkgs; [
      bun
      cloudflared
      foliate
      mosh
      hyfetch
      docker
      chromium
      electrum
      protonplus
      aria2
      viu
      wemeetXwayland
      telegram-desktop
      discord
      ghostty
      resources
      codex
      qq
      qbittorrent-enhanced
      tor-browser
      thunderbird
      wechat
      nexttrace
      steam
      typora
    ];
  };

  # Enable GPU compute support.
  hardware.amdgpu.opencl.enable = true;
  # Steam's client and many games use 32-bit OpenGL/Vulkan.
  hardware.graphics.enable32Bit = true;

  programs.firefox = {
    enable = true;
  };

  # To enable Waydroid.
  virtualisation.waydroid.enable = true;
  # Newer kernel versions may need
  virtualisation.waydroid.package = pkgs.waydroid-nftables;

  # Install VSCode.
  programs.vscode = {
    enable = true;
    package = pkgs.vscodium;
    extensions = with pkgs; [
      vscode-extensions.jnoortheen.nix-ide
      vscode-extensions.ms-vscode-remote.remote-ssh
      vscode-extensions.ms-vscode-remote.remote-ssh-edit
    ];
  };

  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;

  # Enable Flakes support.
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # Enable VirtualBox host and kernel modules (vboxdrv, vboxnetadp, vboxnetflt)
  virtualisation.virtualbox.host.enable = true;

  # Add your user to the vboxusers group
  users.extraGroups.vboxusers.members = [ "your-username" ];

  services.power-profiles-daemon.enable = false;
  services.tlp.enable = true;

  programs.wayfire.enable = true;

  # List packages installed in system profile.
  # You can use https://search.nixos.org/ to find more packages (and options).
  environment.systemPackages = with pkgs; [
    gnumake
    winboat
    v2rayn
    screen
    antigravity-fhs
    appimage-run
    uv
    gnupg
    lsof
    goose
    goose-desktop
    nil
    bubblewrap
    go
    gcc
    unzip
    dig
    nodejs
    gnome-boxes
    dnsmasq
    nixfmt
    android-tools
    git
    vim
    wget
    adwaita-icon-theme
    gnome-browser-connector
    gnome-tweaks
    orchis-theme
    idevicerestore
    #(python313.withPackages (ps: [
    # ps.torchWithVulkan
    #]))
    # ROCm 7.2.3 userland for the Qwen-Image GPU path (see
    # ~/下载/qwen-image/venv-rocm/rocm-env.sh).  The PyTorch ROCm wheels link
    # against these store paths, so pin them here or nix.gc will collect them.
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

  nix.optimise.automatic = true;
  nix.optimise.dates = [ "00:00" ];

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 3d";
  };

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # Copy the NixOS configuration file and link it from the resulting system
  # (/run/current-system/configuration.nix). This is useful in case you
  # accidentally delete configuration.nix.
  # system.copySystemConfiguration = true;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "26.05"; # Did you read the comment?

}
