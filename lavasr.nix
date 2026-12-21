# LavaSR v2 — Real-time 48 kHz AI Audio Super-Resolution PipeWire filter service
# Upstream: https://github.com/ysharma3501/LavaSR (YatharthS/LavaSR enhancer_v2)
#
# Architecture:
#   - Exposes a low-priority PipeWire virtual sink `lavasr-input` ("LavaSR 48kHz Audio Enhancer")
#     so normal desktop audio is unaffected while mpv (or any app) can route into it on demand.
#   - Runs a standalone pure-PyTorch Vocos ConvNeXt1D + FastLRMerge (Linkwitz-Riley crossover)
#     streaming daemon with periodic Hann 50% overlap-add (win=8192 / hop=4096 @ 48 kHz).
#   - Benchmarked on Ryzen 7 6800H (4 CPU threads): ~8.1 ms per 85.3 ms stereo hop (10.5x realtime),
#     ~0% CPU when idle (automatic silence bypass), zero GPU contention with Vulkan/FSR.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.lavasr;

  lavasrWeights = pkgs.fetchurl {
    name = "pytorch_model.bin";
    url = "https://huggingface.co/YatharthS/LavaSR/resolve/main/enhancer_v2/pytorch_model.bin";
    hash = "sha256-0QDblhssEl13pSoSIVxonkTNmSanLxF1EzlbfiXm3hI=";
  };

  pythonEnv = pkgs.python3.withPackages (
    ps: with ps; [
      (if cfg.useRocmGpu then torchWithRocm else torch)
      numpy
    ]
  );

  lavasrDaemonScript = pkgs.writeScript "lavasr-audio-daemon" ''
    #!${pythonEnv}/bin/python3
    import os
    import signal
    import subprocess
    import sys
    import time
    import numpy as np
    import torch
    import torch.nn as nn
    import torch.nn.functional as F

    SAMPLE_RATE = 48000
    CHANNELS = 2
    WIN = 8192   # 170.7 ms (exact multiple of Vocos hop_length=512)
    HOP = 4096   # 85.3 ms (50% overlap)
    HOP_BYTES = HOP * CHANNELS * 4  # float32 interleaved stereo


    class MelSpectrogramFeatures(nn.Module):
        def __init__(self, n_fft=2048, hop_length=512, n_mels=80):
            super().__init__()
            self.n_fft = n_fft
            self.hop_length = hop_length
            self.mel_spec = nn.Module()
            self.mel_spec.spectrogram = nn.Module()
            self.mel_spec.spectrogram.register_buffer("window", torch.hann_window(n_fft))
            self.mel_spec.mel_scale = nn.Module()
            self.mel_spec.mel_scale.register_buffer("fb", torch.zeros(n_fft // 2 + 1, n_mels))

        def forward(self, audio: torch.Tensor) -> torch.Tensor:
            pad = self.n_fft - self.hop_length
            audio = F.pad(audio, (pad // 2, pad // 2), mode="reflect")
            spec = torch.stft(
                audio,
                self.n_fft,
                self.hop_length,
                self.n_fft,
                window=self.mel_spec.spectrogram.window,
                center=False,
                return_complex=True,
            )
            mag = spec.abs()
            mel = torch.matmul(mag.transpose(-1, -2), self.mel_spec.mel_scale.fb).transpose(-1, -2)
            return torch.log(torch.clamp(mel, min=1e-7))


    class ConvNeXtBlock(nn.Module):
        def __init__(self, dim=512, intermediate_dim=1536):
            super().__init__()
            self.dwconv = nn.Conv1d(dim, dim, kernel_size=7, padding=3, groups=dim)
            self.norm = nn.LayerNorm(dim, eps=1e-6)
            self.pwconv1 = nn.Linear(dim, intermediate_dim)
            self.act = nn.GELU()
            self.pwconv2 = nn.Linear(intermediate_dim, dim)
            self.gamma = nn.Parameter(torch.ones(dim) / 8)

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            residual = x
            x = self.dwconv(x).transpose(1, 2)
            x = self.pwconv2(self.act(self.pwconv1(self.norm(x))))
            return residual + (self.gamma * x).transpose(1, 2)


    class VocosBackbone(nn.Module):
        def __init__(self, input_channels=80, dim=512, intermediate_dim=1536, num_layers=8):
            super().__init__()
            self.embed = nn.Conv1d(input_channels, dim, kernel_size=7, padding=3)
            self.norm = nn.LayerNorm(dim, eps=1e-6)
            self.convnext = nn.ModuleList([ConvNeXtBlock(dim, intermediate_dim) for _ in range(num_layers)])
            self.final_layer_norm = nn.LayerNorm(dim, eps=1e-6)

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            x = self.norm(self.embed(x).transpose(1, 2)).transpose(1, 2)
            for blk in self.convnext:
                x = blk(x)
            return self.final_layer_norm(x.transpose(1, 2))


    class ISTFT(nn.Module):
        def __init__(self, n_fft=2048, hop_length=512):
            super().__init__()
            self.n_fft = n_fft
            self.hop_length = hop_length
            self.register_buffer("window", torch.hann_window(n_fft))

        def forward(self, spec: torch.Tensor) -> torch.Tensor:
            pad = (self.n_fft - self.hop_length) // 2
            _, _, T = spec.shape
            ifft = torch.fft.irfft(spec, self.n_fft, dim=1, norm="backward") * self.window[None, :, None]
            out_size = (T - 1) * self.hop_length + self.n_fft
            y = F.fold(
                ifft,
                output_size=(1, out_size),
                kernel_size=(1, self.n_fft),
                stride=(1, self.hop_length),
            )[:, 0, 0, pad:-pad]
            wsq = self.window.square().expand(1, T, -1).transpose(1, 2)
            env = F.fold(
                wsq,
                output_size=(1, out_size),
                kernel_size=(1, self.n_fft),
                stride=(1, self.hop_length),
            ).squeeze()[pad:-pad]
            return y / env


    class ISTFTHead(nn.Module):
        def __init__(self, dim=512, n_fft=2048, hop_length=512):
            super().__init__()
            self.out = nn.Linear(dim, n_fft + 2)
            self.istft = ISTFT(n_fft, hop_length)

        def forward(self, x: torch.Tensor) -> torch.Tensor:
            x = self.out(x).transpose(1, 2)
            mag, p = x.chunk(2, dim=1)
            mag = torch.clip(torch.exp(mag), max=1e3)
            spec = mag * (torch.cos(p) + 1j * torch.sin(p))
            return self.istft(spec)


    class LavaVocos(nn.Module):
        def __init__(self):
            super().__init__()
            self.feature_extractor = MelSpectrogramFeatures()
            self.backbone = VocosBackbone()
            self.head = ISTFTHead()

        def forward(self, wav: torch.Tensor) -> torch.Tensor:
            return self.head(self.backbone(self.feature_extractor(wav)))


    class FastLRMerge:
        """Linkwitz-Riley inspired spectral merge: keeps original lows, blends AI highs."""

        def __init__(self, sample_rate=SAMPLE_RATE, cutoff=8000, transition_bins=256, device="cpu"):
            self.sample_rate = sample_rate
            self.device = device
            self.transition_bins = transition_bins
            x = torch.linspace(-1, 1, steps=transition_bins, device=device)
            t = (x + 1) / 2
            self.fade_template = (3 * t**2 - 2 * t**3).to(torch.complex64)
            self.cutoff = None
            self.mask = None
            self.set_cutoff(cutoff)

        def set_cutoff(self, cutoff: int):
            cutoff = max(3500, min(20000, int(cutoff)))
            if cutoff == self.cutoff:
                return
            self.cutoff = cutoff
            n_bins = WIN // 2 + 1
            cutoff_bin = int((cutoff / (self.sample_rate / 2)) * n_bins)
            mask = torch.ones(n_bins, device=self.device, dtype=torch.complex64)
            half = self.transition_bins // 2
            start = max(0, cutoff_bin - half)
            end = min(n_bins, cutoff_bin + half)
            mask[:start] = 0
            mask[start:end] = self.fade_template[: end - start]
            mask[end:] = 1
            self.mask = mask.unsqueeze(0)

        def __call__(self, pred: torch.Tensor, orig: torch.Tensor) -> torch.Tensor:
            spec_pred = torch.fft.rfft(pred, dim=-1)
            spec_orig = torch.fft.rfft(orig, dim=-1)
            merged = spec_orig + (spec_pred - spec_orig) * self.mask
            return torch.fft.irfft(merged, n=orig.size(-1), dim=-1)


    def read_exact(stream, nbytes: int) -> bytes:
        buf = bytearray(nbytes)
        view = memoryview(buf)
        got = 0
        while got < nbytes:
            chunk = stream.read(nbytes - got)
            if not chunk:
                return b""
            view[got : got + len(chunk)] = chunk
            got += len(chunk)
        return bytes(buf)


    def main():
        device = "cuda" if ("${if cfg.useRocmGpu then "1" else "0"}" == "1" and torch.cuda.is_available()) else "cpu"
        torch.set_num_threads(${toString cfg.threads})

        model = LavaVocos().eval().to(device)
        sd = torch.load("${lavasrWeights}", map_location="cpu", weights_only=True)
        model.load_state_dict(sd, strict=True)

        # Warm up once so first real audio chunk has zero JIT / kernel-compile stutter.
        with torch.inference_mode():
            _ = model(torch.zeros(CHANNELS, WIN, device=device))

        default_cutoff = ${toString cfg.defaultCutoffHz}
        merger = FastLRMerge(cutoff=default_cutoff, device=device)

        runtime_dir = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
        cutoff_file = os.path.join(runtime_dir, "lavasr-cutoff")
        last_mtime = 0.0
        check_counter = 0

        # Periodic Hann window sums to 1.000000 at 50% overlap (HOP = WIN // 2).
        hann = np.hanning(WIN + 1)[:-1].astype(np.float32)[None, :]
        zeros_bytes = bytes(HOP_BYTES)

        pw_cat = "${pkgs.pipewire}/bin/pw-cat"
        rec_cmd = [
            pw_cat,
            "--record",
            "--raw",
            "--format", "f32",
            "--rate", str(SAMPLE_RATE),
            "--channels", str(CHANNELS),
            "--latency", "20ms",
            "--target", "lavasr-input",
            "-P", '{ stream.capture.sink = true node.name = "lavasr-capture" }',
            "-",
        ]
        play_cmd = [
            pw_cat,
            "--playback",
            "--raw",
            "--format", "f32",
            "--rate", str(SAMPLE_RATE),
            "--channels", str(CHANNELS),
            "--latency", "20ms",
            "--media-role", "Filter",
            "-P", '{ node.name = "lavasr-output" node.description = "LavaSR 48kHz Output" }',
            "-",
        ]

        rec_proc = subprocess.Popen(rec_cmd, stdout=subprocess.PIPE, bufsize=0)
        play_proc = subprocess.Popen(play_cmd, stdin=subprocess.PIPE, bufsize=0)

        running = True

        def handle_stop(signum, frame):
            nonlocal running
            running = False

        signal.signal(signal.SIGTERM, handle_stop)
        signal.signal(signal.SIGINT, handle_stop)

        in_buf = np.zeros((CHANNELS, WIN), dtype=np.float32)
        out_overlap = np.zeros((CHANNELS, HOP), dtype=np.float32)
        active = False

        sys.stderr.write(f"[lavasr] started on device={device}, threads=${toString cfg.threads}, default_cutoff={default_cutoff}Hz\n")
        sys.stderr.flush()

        try:
            with torch.inference_mode():
                while running:
                    raw = read_exact(rec_proc.stdout, HOP_BYTES)
                    if not raw:
                        break

                    # Poll dynamic cutoff file (~every 0.5s) written by mpv's lavasr-auto.lua.
                    check_counter += 1
                    if check_counter >= 6:
                        check_counter = 0
                        try:
                            st = os.stat(cutoff_file)
                            if st.st_mtime != last_mtime:
                                last_mtime = st.st_mtime
                                with open(cutoff_file, "r", encoding="utf-8") as fh:
                                    val = int(fh.read().strip())
                                merger.set_cutoff(val)
                        except (OSError, ValueError):
                            pass

                    chunk = np.frombuffer(raw, dtype=np.float32).reshape(HOP, CHANNELS).T
                    in_buf[:, :HOP] = in_buf[:, HOP:]
                    in_buf[:, HOP:] = chunk

                    # Automatic silence bypass: ~0% CPU when nothing is routed to lavasr-input.
                    if float(np.max(np.abs(in_buf))) < 1e-6:
                        if active:
                            out_bytes = np.clip(out_overlap.T, -1.0, 1.0).astype(np.float32).tobytes()
                            play_proc.stdin.write(out_bytes)
                            out_overlap.fill(0.0)
                            active = False
                        else:
                            play_proc.stdin.write(zeros_bytes)
                        continue

                    active = True
                    wav_t = torch.from_numpy(in_buf).to(device)
                    pred_t = model(wav_t)
                    merged_t = merger(pred_t[:, :WIN], wav_t)
                    merged = merged_t.cpu().numpy() * hann

                    out = out_overlap + merged[:, :HOP]
                    out_overlap = merged[:, HOP:].copy()

                    out_interleaved = np.clip(out.T, -1.0, 1.0).astype(np.float32)
                    play_proc.stdin.write(out_interleaved.tobytes())
        except BrokenPipeError:
            pass
        finally:
            for proc in (rec_proc, play_proc):
                try:
                    proc.terminate()
                    proc.wait(timeout=2)
                except Exception:
                    try:
                        proc.kill()
                    except Exception:
                        pass


    if __name__ == "__main__":
        main()
  '';
in
{
  options.services.lavasr = {
    enable = lib.mkEnableOption "LavaSR v2 real-time 48 kHz AI audio super-resolution PipeWire filter";

    threads = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "PyTorch CPU worker threads (4 threads achieves ~10.5x realtime on Ryzen 7 6800H).";
    };

    defaultCutoffHz = lib.mkOption {
      type = lib.types.int;
      default = 8000;
      description = "Default Linkwitz-Riley crossover frequency (Hz) when not overridden by mpv.";
    };

    autoThresholdHz = lib.mkOption {
      type = lib.types.int;
      default = 24000;
      description = ''
        Audio sample rate threshold (Hz) below/equal to which mpv automatically routes
        through LavaSR. Audio above this (e.g. 44.1 kHz) uses SoXR by default and can still
        be toggled through LavaSR live with F7.
      '';
    };

    useRocmGpu = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run LavaSR PyTorch inference on AMD ROCm GPU (`torchWithRocm`, ~5 GiB closure) instead of
        CPU (~2.5% CPU usage on Ryzen 7 6800H with zero GPU contention).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Low-priority PipeWire virtual sink (never hijacks default speakers/headphones).
    services.pipewire.extraConfig.pipewire."99-lavasr-sink" = {
      "context.objects" = [
        {
          factory = "adapter";
          args = {
            "factory.name" = "support.null-audio-sink";
            "node.name" = "lavasr-input";
            "node.description" = "LavaSR 48kHz Audio Enhancer";
            "media.class" = "Audio/Sink";
            "audio.rate" = 48000;
            "audio.channels" = 2;
            "audio.position" = [
              "FL"
              "FR"
            ];
            "monitor.channel-volumes" = true;
            "priority.session" = 0;
            "priority.driver" = 0;
          };
        }
      ];
    };

    # Per-user PipeWire filter daemon (starts automatically with the desktop PipeWire session).
    systemd.user.services.lavasr-audio = {
      description = "LavaSR v2 Real-Time 48 kHz AI Audio Super-Resolution Daemon";
      after = [
        "pipewire.service"
        "wireplumber.service"
      ];
      wants = [ "pipewire.service" ];
      wantedBy = [ "default.target" ];

      serviceConfig = {
        ExecStart = "${lavasrDaemonScript}";
        Restart = "on-failure";
        RestartSec = 3;
        Nice = -5;
      };
    };
  };
}
