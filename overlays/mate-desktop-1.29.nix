final: prev: {
  mate-desktop = prev.mate-desktop.overrideAttrs (oldAttrs: {
    version = "1.29.0";

    # 1.29.0 is published as a GitHub release asset but is not yet in the
    # pub.mate-desktop.org release directory used by the nixpkgs package.
    src = final.fetchurl {
      url = "https://github.com/mate-desktop/mate-desktop/releases/download/v1.29.0/mate-desktop-1.29.0.tar.xz";
      hash = "sha256-wO4qn46bZWCavQ2HwEAghSz3FW+uBuRRjrRXPdUKYyo=";
    };
  });
}
