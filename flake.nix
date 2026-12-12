{
  description = "Celia's NixOS configuration";

  # ---------------------------------------------------------------------------
  # Binary cache hints
  #
  # These are suggested to any `nix` invocation that evaluates this flake.
  # They are NOT enforced — users can opt out with --no-accept-flake-config.
  # ---------------------------------------------------------------------------
  nixConfig = {
    extra-substituters = [
      # Prebuilt sing-box / sfd-nix closures (see the sfd-nix README).
      "https://sfd-nix.cachix.org"
      # Official NixOS cache as a fallback (the China mirrors in
      # configuration.nix may not carry every package sfd-nix pins).
      "https://cache.nixos.org"
    ];
    extra-trusted-public-keys = [
      "sfd-nix.cachix.org-1:SX5EpvFvgFZXgG94/0fX1L+lUWQ90dPq0Ieor7/rDig="
    ];
  };

  # ---------------------------------------------------------------------------
  # Inputs — pinned by flake.lock; update with `nix flake update`
  # ---------------------------------------------------------------------------
  inputs = {
    # Main package set.  Switch to a stable branch (e.g. nixos-25.05) if you
    # prefer a slower-moving channel.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # sfd-nix: provides sing-box desktop/daemon NixOS modules and a Cachix
    # binary cache so those packages don't need to be compiled locally.
    sfd-nix.url = "git+https://forge.asnk.io/sugar/sfd-nix";

    # nixflake-checker: a small module that pops a notification whenever
    # flake inputs have updates available.
    nixflake-checker.url = "github:CeliaMeow2333/nixflake-update-checker";

    # freegoxing-nur: personal NUR repository providing lceda-pro (EasyEDA Pro).
    freegoxing-nur = {
      url = "github:freegoxing/nur-packages";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # oos-oom: local YouTube AI slop thumbnail detector microservice + userscript.
    oos-oom = {
      url = "git+https://tangled.org/pluie.me/oos-oom";
      flake = false;
    };
  };

  # ---------------------------------------------------------------------------
  # Outputs
  # ---------------------------------------------------------------------------
  outputs =
    {
      self,
      nixpkgs,
      sfd-nix,
      nixflake-checker,
      ...
    }@inputs:
    {
      nixosConfigurations = {
        # Build / switch with:
        #   sudo nixos-rebuild switch --flake /etc/nixos#nixos
        nixos = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";

          # Pass all flake inputs through to modules so they can reference
          # inputs.sfd-nix, inputs.nixflake-checker, etc. if needed.
          specialArgs = { inherit inputs; };

          modules = [
            # Core system configuration (hardware + software).
            ./configuration.nix

            # sing-box desktop / daemon NixOS module from sfd-nix.
            sfd-nix.nixosModules.default

            # Flake update-checker module + enable the check service.
            nixflake-checker.nixosModules.default
            { programs.nixflake-check.enable = true; }
          ];
        };
      };
    };
}
