{
  description = "Celia's simple NixOS flake";

  nixConfig = {
    extra-substituters = [
      "https://sfd-nix.cachix.org"
      "https://cache.nixos.org"
    ];
    extra-trusted-public-keys = [
      "sfd-nix.cachix.org-1:SX5EpvFvgFZXgG94/0fX1L+lUWQ90dPq0Ieor7/rDig="
    ];
  };

  inputs = {
    # nixpkgs.url = "https://mirrors.ustc.edu.cn/nix-channels/nixos-26.05/nixexprs.tar.xz";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    sfd-nix.url = "git+https://forge.asnk.io/sugar/sfd-nix";
    nixflake-checker.url = "github:CeliaMeow2333/nixflake-update-checker";
  };

  outputs = { self, nixpkgs, ... }@inputs: {
    specialArgs = { inherit inputs; };
    nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        inputs.sfd-nix.nixosModules.default
        inputs.nixflake-checker.nixosModules.default
	{ programs.nixflake-check.enable = true; }
      ];
    };
  };
}
