# Aria2 headless download daemon + AriaNg web frontend (via Nginx over Tailscale)
#
# Access over Tailscale (or localhost):
#   Web UI:  http://nixos.tailc2e4fc.ts.net:6880/  (or http://100.82.155.113:6880/)
#   RPC:     proxied at /jsonrpc on the same port (HTTP & WebSocket)
#
# Downloads are stored in /srv/aria2 and symlinked to /home/celia/Downloads/aria2.
# The RPC secret token is auto-generated on first boot at /etc/aria2/rpc-secret
# (mode 0600, root:root — not tracked in git).

{
  lib,
  pkgs,
  ...
}:

let
  rpcPort = 6800;
  webPort = 6880;
  downloadDir = "/srv/aria2";
  rpcSecretFile = "/etc/aria2/rpc-secret";
in
{
  # ---------------------------------------------------------------------------
  # Aria2 daemon
  # ---------------------------------------------------------------------------

  services.aria2 = {
    enable = true;
    # Do not open LAN/public firewall ports — Nginx proxies /jsonrpc and
    # tailscale0 is already in networking.firewall.trustedInterfaces.
    openPorts = false;
    inherit rpcSecretFile;
    downloadDirPermission = "0775";
    serviceUMask = "0002";

    settings = {
      dir = downloadDir;
      rpc-listen-port = rpcPort;
      rpc-listen-all = false; # localhost only; reached remotely via Nginx /jsonrpc
      rpc-allow-origin-all = true;

      # Persist and restore unfinished downloads across restarts.
      input-file = "/var/lib/aria2/aria2.session";
      save-session-interval = 60;

      # Download performance & ergonomics.
      continue = true;
      max-concurrent-downloads = 5;
      max-connection-per-server = 16;
      split = 16;
      min-split-size = "1M";
      file-allocation = "falloc";

      # BitTorrent defaults (stop seeding once complete on a laptop).
      enable-dht = true;
      bt-enable-lpd = true;
      enable-peer-exchange = true;
      seed-time = 0;
    };
  };

  # Auto-generate an RPC secret token if /etc/aria2/rpc-secret does not exist yet.
  systemd.services.aria2-init-secret = {
    description = "Generate Aria2 RPC secret if missing";
    before = [ "aria2.service" ];
    wantedBy = [ "aria2.service" ];
    unitConfig.ConditionPathExists = "!${rpcSecretFile}";
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      install -d -m 0700 /etc/aria2
      ${pkgs.openssl}/bin/openssl rand -hex 16 > ${rpcSecretFile}
      chmod 0600 ${rpcSecretFile}
    '';
  };

  systemd.services.aria2 = {
    requires = [ "aria2-init-secret.service" ];
    after = [ "aria2-init-secret.service" ];
  };

  # Allow celia full access to downloaded files (both via group membership and
  # immediate POSIX ACLs) and expose a convenient symlink in ~/Downloads.
  users.users.celia.extraGroups = [ "aria2" ];

  systemd.tmpfiles.rules = lib.mkAfter [
    "A+ ${downloadDir} - - - - u:celia:rwx,d:u:celia:rwx"
    "L+ /home/celia/Downloads/aria2 - celia users - ${downloadDir}"
  ];

  # ---------------------------------------------------------------------------
  # AriaNg web UI + /jsonrpc reverse proxy (Nginx)
  # ---------------------------------------------------------------------------

  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;

    virtualHosts."ariang" = {
      default = true;
      listen = [
        {
          addr = "0.0.0.0";
          port = webPort;
        }
        {
          addr = "[::]";
          port = webPort;
        }
      ];

      # Defense-in-depth: only accept connections from localhost and Tailscale.
      extraConfig = ''
        allow 127.0.0.1;
        allow ::1;
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
      '';

      root = "${pkgs.ariang}/share/ariang";

      locations."/" = {
        index = "index.html";
        tryFiles = "$uri $uri/ /index.html";
      };

      locations."/jsonrpc" = {
        proxyPass = "http://127.0.0.1:${toString rpcPort}/jsonrpc";
        proxyWebsockets = true;
      };
    };
  };
}
