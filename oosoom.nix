# oos-oom ("out of sight, out of mind") — YouTube AI slop detector microservice
# Upstream: https://tangled.org/pluie.me/oos-oom
#
# Note on AMD ROCm / MIGraphX vs OpenVINO(CPU) for oos-oom:
#   • `raiw-source-classify` is hardcoded to CPUExecutionProvider and imports `cv2`.
#   • `s-gehring/detectra-openfake` uses 8-bit MatMulNBits, which AMD MIGraphX 7.2.4
#     does not support (only 4-bit is supported), and `libmigraphx_tf.so` collides
#     with `opencv4`'s `tensor_shape.proto` in shared `libprotobuf`.
#   • Standard `python3Packages.onnxruntime` with `OpenVINO(CPU)` runs Detectra in
#     ~110 ms on Ryzen 7 6800H with zero conflicts and zero GPU contention.

{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:

let
  cfg = config.services.oosoom;
  pyPkgs = pkgs.python3Packages;

  raiw-source-classify = pyPkgs.buildPythonPackage rec {
    pname = "raiw-source-classify";
    version = "0.11.0";
    format = "wheel";

    src = pkgs.fetchurl {
      url = "https://files.pythonhosted.org/packages/53/6e/fe3eab368691984e94f6f168ef3e74ccb859ef6ed79cb36da5d5d7713059/raiw_source_classify-0.11.0-py3-none-any.whl";
      sha256 = "d55db0f904c76f45a46442df560bb6d6c3eb22cc72f01ee66da856bd9a0bef7b";
    };

    # nixpkgs ships OpenCV Python bindings under `opencv4`, not PyPI's `opencv-python-headless`.
    pythonRemoveDeps = [ "opencv-python-headless" ];

    dependencies = with pyPkgs; [
      huggingface-hub
      numpy
      onnxruntime
      opencv4
      pillow
    ];

    doCheck = false;
    pythonImportsCheck = [ "raiw_source_classify" ];
  };

  oosoomPkg = pyPkgs.buildPythonApplication {
    pname = "oosoom";
    version = "0.1.0";
    pyproject = true;

    src = inputs.oos-oom;

    patches = [
      ./patches/oosoom-ort-provider.patch
      ./patches/oosoom-bilibili.patch
    ];

    build-system = with pyPkgs; [
      hatchling
    ];

    dependencies = with pyPkgs; [
      certifi
      huggingface-hub
      numpy
      onnxruntime
      pillow
      raiw-source-classify
      torch
      urllib3
    ];

    postInstall = ''
      install -Dm644 oosoom.user.js "$out/share/oosoom/oosoom.user.js"
      install -Dm644 ${./oosoom-bilibili.user.js} "$out/share/oosoom/oosoom-bilibili.user.js"
    '';

    doCheck = false;
    pythonImportsCheck = [ "oosoom" ];

    meta = with lib; {
      description = "YouTube AI slop thumbnail detector microservice and userscript";
      homepage = "https://tangled.org/pluie.me/oos-oom";
      license = licenses.cc0;
      mainProgram = "oosoom";
    };
  };
in
{
  options.services.oosoom = {
    enable = lib.mkEnableOption "oosoom YouTube AI slop detector user service";

    package = lib.mkOption {
      type = lib.types.package;
      default = oosoomPkg;
      description = "The oosoom package to install and run.";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Bind address for the local HTTP microservice.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8765;
      description = "Port for the local HTTP microservice.";
    };

    ortDevice = lib.mkOption {
      type = lib.types.str;
      default = "openvino-cpu";
      description = ''
        ONNX Runtime device selection (`openvino-cpu`, `auto`, `gpu`, `cpu`, `npu`).
        `openvino-cpu` skips Intel OpenVINO GPU probing on AMD systems and runs
        Detectra directly via OpenVINO on CPU (~110 ms on Ryzen 7 6800H).
      '';
    };

    threads = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "Number of CPU inference threads.";
    };

    nice = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = "systemd Nice value for background inference.";
    };

    extraEnvironment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment variables passed to the oosoom user service.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Expose `oosoom` and `oosoom-train` CLIs.
    environment.systemPackages = [ cfg.package ];

    # Keep the Tampermonkey userscripts at stable paths for easy installation.
    environment.etc."oosoom/oosoom.user.js".source = "${cfg.package}/share/oosoom/oosoom.user.js";
    environment.etc."oosoom/oosoom-bilibili.user.js".source =
      "${cfg.package}/share/oosoom/oosoom-bilibili.user.js";

    # Run as a per-user systemd service so cache.db / meta_nn.pt live in ~/.cache/oosoom
    # and match `oosoom-train` without permission issues.
    systemd.user.services.oosoom = {
      description = "oosoom — YouTube AI Slop Detector microservice";
      after = [ "network-online.target" ];
      wantedBy = [ "default.target" ];

      environment = {
        PYTHONUNBUFFERED = "1";
        OOSOOM_HOST = cfg.host;
        OOSOOM_PORT = toString cfg.port;
        OOSOOM_ORT_DEVICE = cfg.ortDevice;
        OOSOOM_THREADS = toString cfg.threads;
        # systemd applies Nice below; avoid double-nicing inside Python.
        OOSOOM_NICE = "0";
      }
      // cfg.extraEnvironment;

      serviceConfig = {
        ExecStart = "${cfg.package}/bin/oosoom";
        Restart = "on-failure";
        RestartSec = 5;
        Nice = cfg.nice;
      };
    };
  };
}
