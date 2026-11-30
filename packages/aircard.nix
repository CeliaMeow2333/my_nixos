{ lib
, stdenv
, rustPlatform
, pkg-config
, libimobiledevice
, libplist
, libusbmuxd
, makeWrapper
, libglvnd
, libxkbcommon
, xorg
, fetchFromGitHub
}:

rustPlatform.buildRustPackage (finalAttrs: {
  pname = "aircard-linux";
  version = "0.2.0";

  src = fetchFromGitHub {
    owner = "hoicau";
    repo = "AirCard-Linux";
    rev = "3a0cfa9b85834310932832095f00fc17750e574b";
    hash = "sha256-dPblrAjDqatoRGKrjegflcd+wHSEOvh9A94xusVkCHY=";
  };

  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [
    pkg-config
    libimobiledevice
    libplist
    libusbmuxd
  ];

  buildAndTestSubdir = null;

  postInstall = ''
    install -Dm644 LICENSE $out/share/doc/aircard-linux/LICENSE
  '';

  # eframe/glutin load libGL at runtime; NixOS keeps it outside the default RPATH.
  postFixup = ''
    wrapProgram $out/bin/aircard-gui \
      --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [
        libglvnd
        libxkbcommon
        xorg.libX11
        xorg.libXcursor
        xorg.libXi
        xorg.libXrandr
      ]}
  '';

  meta = {
    description = "Apple Wallet card artwork customizer for iOS 18+ (no jailbreak)";
    homepage = "https://github.com/hoicau/AirCard-Linux";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "aircard-gui";
  };
})
