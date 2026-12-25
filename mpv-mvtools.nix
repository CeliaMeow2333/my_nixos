# mpv + VapourSynth MVTools (90Hz) + Auto 4K & AMD FSR GPU Super-Resolution + Firefox ff2mpv
#
# Automatic per-resolution pipeline (tuned for Ryzen 7 6800H + Radeon 680M 90Hz):
#   - Native 4K (2160p): pure GPU zero-copy VA-API decode (`hwdec=vaapi`) + mpv native
#     `tscale=oversample` interpolation (zero MVTools overhead, <5% CPU, <300 MiB RAM).
#   - <= 1440p (1080p / 720p / 1440p): copy-back VA-API decode + MVTools 90Hz optical-flow
#     frame interpolation + AMD FSR (`FSR.glsl`) GPU super-resolution to 4K.
#   - Press `F` (Shift+F) in mpv to open the interactive resolution selector (`quality-menu`).
#   - YouTube subtitles (zh/en/ja + auto-subs) & SponsorBlock auto-skip built in.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.mpv-mvtools;

  vapoursynthWithMvtools = pkgs.vapoursynth.withPlugins [
    pkgs.vapoursynth-mvtools
  ];

  mpvUnwrapped = pkgs.mpv-unwrapped.override {
    vapoursynthSupport = true;
    vapoursynth = vapoursynthWithMvtools;
  };

  lavasrAutoScript = pkgs.writeTextDir "share/mpv/scripts/lavasr-auto.lua" ''
    -- Automatically routes low-sample-rate audio (<= autoThresholdHz) through PipeWire's
    -- LavaSR 48 kHz AI audio enhancer sink, and allows manual toggling for any video via F7.
    local mp = require 'mp'

    local SINK = "pipewire/lavasr-input"
    local AUTO_THRESHOLD = ${toString config.services.lavasr.autoThresholdHz}
    local LATENCY_COMP = -0.125 -- compensates 85.3ms OLA hop + ~40ms PipeWire I/O latency

    local runtime_dir = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
    local cutoff_file = runtime_dir .. "/lavasr-cutoff"

    local manual_override = nil -- nil = auto, true = forced on, false = forced off
    local active = false

    local function sink_exists()
        local devs = mp.get_property_native("audio-device-list") or {}
        for _, d in ipairs(devs) do
            if d.name == SINK then
                return true
            end
        end
        return false
    end

    local function write_cutoff(hz)
        local f = io.open(cutoff_file, "w")
        if f then
            f:write(tostring(math.floor(hz)))
            f:close()
        end
    end

    local function pick_cutoff(sr)
        if sr and sr > 0 and sr <= 24000 then
            return math.max(3500, math.min(12000, math.floor(sr / 2)))
        end
        -- For 32kHz / 44.1kHz when manually toggled on, preserve original audio up to 14 kHz
        return 14000
    end

    local function apply_state(show_osd)
        local sr = mp.get_property_number("audio-params/samplerate")
        if not sr or sr <= 0 then
            return
        end

        local want_on
        if manual_override ~= nil then
            want_on = manual_override
        else
            want_on = (sr <= AUTO_THRESHOLD)
        end

        if want_on then
            if not sink_exists() then
                if show_osd then
                    mp.osd_message("LavaSR: 未检测到 PipeWire 虚拟节点 lavasr-input")
                end
                return
            end
            local cutoff = pick_cutoff(sr)
            write_cutoff(cutoff)
            mp.set_property("audio-device", SINK)
            mp.set_property_number("audio-delay", LATENCY_COMP)
            active = true
            if show_osd then
                mp.osd_message(string.format("LavaSR 48kHz: 开启 (源 %dHz -> 48kHz, cutoff %dHz)", sr, cutoff))
            end
        else
            if active or mp.get_property("audio-device") == SINK then
                mp.set_property("audio-device", "auto")
                mp.set_property_number("audio-delay", 0)
            end
            active = false
            if show_osd then
                mp.osd_message(string.format("LavaSR 48kHz: 关闭 (SoXR 直通, 源 %dHz)", sr))
            end
        end
    end

    mp.register_event("file-loaded", function()
        manual_override = nil
        mp.add_timeout(0.3, function()
            apply_state(false)
            if active then
                local sr = mp.get_property_number("audio-params/samplerate") or 0
                mp.osd_message(string.format("LavaSR 48kHz: 自动开启 (源 %dHz -> 48kHz)", sr))
            end
        end)
    end)

    mp.add_key_binding("F7", "lavasr-toggle", function()
        if active then
            manual_override = false
        else
            manual_override = true
        end
        apply_state(true)
    end)
  ''
  // {
    scriptName = "lavasr-auto.lua";
  };

  mpvPkg = pkgs.mpv.override {
    mpv-unwrapped = mpvUnwrapped;
    scripts =
      [
        pkgs.mpvScripts.quality-menu
      ]
      ++ lib.optionals cfg.sponsorblock.enable [
        pkgs.mpvScripts.sponsorblock-minimal
      ]
      ++ lib.optionals config.services.lavasr.enable [
        lavasrAutoScript
      ];
    extraMakeWrapperArgs = [
      # mpv 0.42+ loads libvapoursynth-script.so via dlopen() at runtime
      "--prefix"
      "LD_LIBRARY_PATH"
      ":"
      "${vapoursynthWithMvtools}/lib"
    ];
  };

  ff2mpvPkg = pkgs.ff2mpv.override {
    mpv = mpvPkg;
  };

  shaderDir = "${pkgs.mpv-shim-default-shaders}/share/mpv-shim-default-shaders/shaders";
  fsrShaders = "${shaderDir}/FSR.glsl";
  fsrcnnxShaders = "${shaderDir}/FSRCNNX_x2_8-0-4-1.glsl:${shaderDir}/SSimDownscaler.glsl";
  anime4kShaders = lib.concatStringsSep ":" [
    "${shaderDir}/Anime4K_Clamp_Highlights.glsl"
    "${shaderDir}/Anime4K_Restore_CNN_M.glsl"
    "${shaderDir}/Anime4K_Upscale_CNN_x2_M.glsl"
    "${shaderDir}/Anime4K_AutoDownscalePre_x2.glsl"
    "${shaderDir}/Anime4K_AutoDownscalePre_x4.glsl"
    "${shaderDir}/Anime4K_Upscale_CNN_x2_S.glsl"
  ];

  mvtoolsScriptPath = "/etc/mpv/mvtools-90hz.vpy";
  mvtoolsFilter = "@mvtools:vapoursynth=${mvtoolsScriptPath}:buffered-frames=3:concurrent-frames=6";

  mvtoolsScript = ''
    import math
    import vapoursynth as vs

    core = vs.core
    core.num_threads = ${toString cfg.threads}
    # Keep VapourSynth frame cache compact to avoid starving iGPU shared RAM
    core.max_cache_size = 512

    clip = video_in

    fallback_fps = float(${toString cfg.targetFps})
    raw_display_fps = float(display_fps) if ("display_fps" in globals() and display_fps) else 0.0
    dst_fps = raw_display_fps if (50.0 <= raw_display_fps <= 240.0) else fallback_fps

    src_fps = float(container_fps) if ("container_fps" in globals() and container_fps) else 0.0

    # Only run MVTools for <= 1080p (any fps) or <= 1440p @ <= 35fps (safe pixel-rate budget).
    # 1440p60 and 4K stay on zero-copy VA-API + mpv's built-in tscale=oversample (0 drops).
    should_interpolate = (
        src_fps > 1.0
        and src_fps < (dst_fps - 2.0)
        and (
            (clip.width <= 1920 and clip.height <= 1080)
            or (
                clip.width <= ${toString cfg.mvtoolsMaxWidth}
                and clip.height <= ${toString cfg.mvtoolsMaxHeight}
                and src_fps <= 35.0
            )
        )
    )

    if should_interpolate:
        if clip.format is None or clip.format.color_family != vs.YUV or clip.format.bits_per_sample > 8:
            clip = core.resize.Bicubic(clip, format=vs.YUV420P8)

        src_num = int(round(src_fps * 1000))
        src_den = 1000
        g_src = math.gcd(src_num, src_den)
        src_num //= g_src
        src_den //= g_src

        dst_num = int(round(dst_fps * 1000))
        dst_den = 1000
        g_dst = math.gcd(dst_num, dst_den)
        dst_num //= g_dst
        dst_den //= g_dst

        # Adaptive block size for Ryzen 7 6800H:
        #   <= 1080p: blksize=16, overlap=4 (~310 fps @ 30->90, ~200+ fps @ 60->90)
        #   <= 1440p: blksize=32, overlap=8 (~200 fps @ 30->90, ~130+ fps @ 60->90)
        if clip.width <= 1920 and clip.height <= 1080:
            blksize, overlap, search, searchparam = 16, 4, 3, 2
        else:
            blksize, overlap, search, searchparam = 32, 8, 3, 2

        clip = core.std.AssumeFPS(clip, fpsnum=src_num, fpsden=src_den)
        sup = core.mv.Super(clip, pel=1, hpad=blksize, vpad=blksize)
        bvec = core.mv.Analyse(
            sup,
            blksize=blksize,
            overlap=overlap,
            isb=True,
            search=search,
            searchparam=searchparam,
            dct=0,
        )
        fvec = core.mv.Analyse(
            sup,
            blksize=blksize,
            overlap=overlap,
            isb=False,
            search=search,
            searchparam=searchparam,
            dct=0,
        )
        clip = core.mv.BlockFPS(
            clip,
            sup,
            bvec,
            fvec,
            num=dst_num,
            den=dst_den,
            mode=3,
            ml=100,
            thscd1=400,
            thscd2=130,
        )

    clip.set_output()
  '';
in
{
  options.programs.mpv-mvtools = {
    enable = lib.mkEnableOption "mpv with MVTools 90Hz, auto 4K + AMD FSR super-resolution, and Firefox ff2mpv";

    targetFps = lib.mkOption {
      type = lib.types.int;
      default = 90;
      description = "Fallback target refresh rate (Hz) when display_fps is unavailable.";
    };

    maxHeight = lib.mkOption {
      type = lib.types.int;
      default = 2160;
      description = "Maximum preferred stream height for yt-dlp (default 2160p / 4K).";
    };

    mvtoolsMaxWidth = lib.mkOption {
      type = lib.types.int;
      default = 2560;
      description = "Maximum video width for automatic MVTools 90Hz interpolation (default 1440p).";
    };

    mvtoolsMaxHeight = lib.mkOption {
      type = lib.types.int;
      default = 1440;
      description = "Maximum video height for automatic MVTools 90Hz interpolation (default 1440p; 4K uses zero-copy VA-API).";
    };

    threads = lib.mkOption {
      type = lib.types.int;
      default = 12;
      description = "Number of VapourSynth worker threads (12 is tuned for Ryzen 7 6800H 8C/16T).";
    };

    gpuUpscale = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Automatically enable AMD FSR GPU super-resolution when video height < 2160p.";
    };

    ytdlCookiesFromBrowser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "firefox:~/.config/mozilla/firefox";
      description = ''
        Optional yt-dlp `cookies-from-browser` value (useful for Bilibili 1080p+/4K streams
        and logged-in YouTube playback).
      '';
    };

    subLangs = lib.mkOption {
      type = lib.types.str;
      default = "zh-Hans,zh-Hant,zh,en.*,ja";
      description = "Comma-separated yt-dlp subtitle language patterns to load for online videos.";
    };

    sponsorblock = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable SponsorBlock in mpv to automatically skip YouTube sponsor segments.";
      };

      categories = lib.mkOption {
        type = lib.types.str;
        default = "sponsor;selfpromo;interaction;intro;outro;preview";
        description = ''
          Semicolon-separated SponsorBlock categories to skip
          (e.g. sponsor, selfpromo, interaction, intro, outro, preview, filler, music_offtopic).
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      mpvPkg
      vapoursynthWithMvtools
      pkgs.yt-dlp
    ];

    # Firefox native messaging host + automatic (removable) installation of the ff2mpv add-on.
    programs.firefox = {
      nativeMessagingHosts.packages = [ ff2mpvPkg ];
      policies.ExtensionSettings."ff2mpv@yossarian.net" = {
        install_url = "https://addons.mozilla.org/firefox/downloads/latest/ff2mpv/latest.xpi";
        installation_mode = "normal_installed";
      };
    };

    # System-wide mpv configuration (/etc/mpv is mpv's built-in sysconfdir).
    environment.etc."mpv/mvtools-90hz.vpy".text = mvtoolsScript;

    environment.etc."mpv/script-opts/sponsorblock_minimal.conf" = lib.mkIf cfg.sponsorblock.enable {
      text = ''
        categories=${cfg.sponsorblock.categories}
        hash=true
      '';
    };

    environment.etc."mpv/mpv.conf".text = ''
      # Video output — Wayland + Vulkan on AMD Radeon 680M (RDNA 2)
      vo=gpu-next
      gpu-api=vulkan
      scale=ewa_lanczossharp
      dscale=mitchell
      cscale=bilinear

      # Default to zero-copy VA-API hardware decoding (used directly for native 4K streams)
      hwdec=vaapi
      hwdec-codecs=all

      # Audio — high-precision SoXR resampler (44.1 kHz -> 48 kHz cleanly without artifacts;
      # low sample rates <= 24 kHz auto-route through PipeWire LavaSR 48 kHz, F7 to toggle live)
      ao=pipewire
      audio-swresample-o=resampler=soxr,precision=28

      # Sync to display refresh rate (90Hz); smooth temporal resampling for 4K / fallback
      video-sync=display-resample
      interpolation=yes
      tscale=oversample

      # Online video streaming & YouTube subtitles via yt-dlp (prefer 4K, auto-fallback if unavailable/VIP)
      ytdl-format=bestvideo[height<=${toString cfg.maxHeight}]+bestaudio/best[height<=${toString cfg.maxHeight}]/best
      ytdl-raw-options-append=no-playlist=
      ytdl-raw-options-append=write-sub=
      ytdl-raw-options-append=write-auto-sub=
      ytdl-raw-options-append=sub-langs=${cfg.subLangs}
      ${lib.optionalString (cfg.ytdlCookiesFromBrowser != null) "ytdl-raw-options-append=cookies-from-browser=${cfg.ytdlCookiesFromBrowser}"}
      cache=yes
      demuxer-max-bytes=150MiB
      demuxer-max-back-bytes=50MiB

      # Subtitles (prefer Chinese -> English -> Japanese; press `v` to toggle, `j` to cycle)
      slang=zh-Hans,zh-CN,chs,sc,zh-Hant,zh-TW,zh,en,eng,ja,jpn
      sub-auto=fuzzy
      sub-visibility=yes
      sub-font-size=44
      sub-border-size=2.5

      # Playback ergonomics
      force-window=immediate
      keep-open=yes
      save-position-on-quit=no

      # ── Auto MVTools 90Hz for <= 1080p (any fps) or <= 1440p @ <= 35fps ────
      # 1440p60 and 4K stay on zero-copy VA-API + tscale=oversample (0 dropped frames).
      [mvtools-90hz]
      profile-desc="Auto MVTools 90Hz (<= 1080p, or <= ${toString cfg.mvtoolsMaxHeight}p @ <= 35fps)"
      profile-cond=height > 0 and ((height <= 1080) or (height <= ${toString cfg.mvtoolsMaxHeight} and container_fps > 0 and container_fps <= 35))
      profile-restore=copy
      hwdec=auto-copy
      interpolation=no
      vf=${mvtoolsFilter}

      ${lib.optionalString cfg.gpuUpscale ''
        # ── Auto GPU Super-Resolution (AMD FSR) when source < 3200x1800 ───────
        # Videos >= 3200x1800 (e.g. 3200x1800, 3840x2160 4K, 3840x1600 4K 21:9) skip upscaling.
        [gpu-upscale-to-4k]
        profile-desc="Auto GPU AMD FSR super-resolution (source < 3200x1800)"
        profile-cond=width > 0 and height > 0 and width < 3200 and height < 1800
        profile-restore=copy
        glsl-shaders="${fsrShaders}"
      ''}
    '';

    environment.etc."mpv/input.conf".text = ''
      # Interactive resolution / quality selector (YouTube, Bilibili, etc.)
      F     script-binding quality_menu/video_formats_toggle
      Alt+f script-binding quality_menu/audio_formats_toggle

      # Toggle MVTools 90Hz VapourSynth interpolation on/off live
      F6 vf toggle ${mvtoolsFilter} ; show-text "Video filters: ''${vf}"

      # Switch GPU super-resolution shader presets on the fly
      Ctrl+1 no-osd change-list glsl-shaders set "${fsrShaders}" ; show-text "GPU 超分: AMD FSR -> 4K (默认)"
      Ctrl+2 no-osd change-list glsl-shaders set "${fsrcnnxShaders}" ; show-text "GPU 超分: FSRCNNX x2 -> 4K"
      Ctrl+3 no-osd change-list glsl-shaders set "${anime4kShaders}" ; show-text "GPU 超分: Anime4K -> 4K"
      Ctrl+0 no-osd change-list glsl-shaders clr "" ; show-text "GPU 超分: 已关闭 (原生渲染)"
    '';
  };
}
