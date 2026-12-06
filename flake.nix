{
  description = "Open-source PICO Connect (v20.6.7) for Linux — primarily built for PICO Space Pro (DP-VR Direct Mode, SteamVR, Hand/Face/Eye Tracking, Wayland PCH)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      # pkgconf follows GStreamer and GLib's Requires.private when Zig requests C flags.
      mediaPcDeps = p: with p; [
        libsysprof-capture
        pcre2
        libunwind
        elfutils
        orc
      ];

      mkPicoConnect = pkgs':
        let
          lib = pkgs'.lib;
          runtimeBins = with pkgs'; [
            ffmpeg-full
            pipewire
            pulseaudio
            xdg-utils
            wlr-randr
            wf-recorder
            xrandr
            procps
            gst_all_1.gstreamer
          ];
          gstPluginPath = lib.makeSearchPath "lib/gstreamer-1.0" (with pkgs'; [
            pipewire
            gst_all_1.gstreamer.out
            gst_all_1.gst-plugins-base
            gst_all_1.gst-plugins-good
            gst_all_1.gst-plugins-bad
            gst_all_1.gst-plugins-ugly
          ]);
          src = lib.cleanSourceWith {
            src = ./.;
            filter = path: type:
              let
                base = baseNameOf (toString path);
                rel = lib.removePrefix (toString ./. + "/") (toString path);
              in
              !(builtins.elem base [ "zig-out" ".zig-cache" ]
                || base == ".git"
                || rel == "steamvr-driver/build"
                || lib.hasPrefix "steamvr-driver/build/" rel);
          };
        in
        pkgs'.stdenv.mkDerivation {
          pname = "pico-connect-linux";
          version = "0.0.1";

          inherit src;

          nativeBuildInputs = with pkgs'; [
            zig
            (python3.withPackages (p: [ p.protobuf ]))
            protobuf
            pkgconf
            makeWrapper
          ];

          buildInputs = with pkgs'; [
            gst_all_1.gstreamer
            gst_all_1.gst-plugins-base
            glib
            systemd
            libei
            avahi
            libdrm
            curl
            openvr
            vulkan-headers
            libusb1
          ] ++ mediaPcDeps pkgs';

          PROTOC = "${pkgs'.protobuf}/bin/protoc";
          OPENVR_INCLUDE = "${pkgs'.openvr}/include/openvr";
          VULKAN_INCLUDE = "${pkgs'.vulkan-headers}/include";

          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            zig build -Doptimize=safe -j"$NIX_BUILD_CORES"
            runHook postBuild
          '';

          nativeCheckInputs = [ pkgs'.ffmpeg-full pkgs'.dbus ];
          doCheck = true;
          checkPhase = ''
            runHook preCheck
            export GST_PLUGIN_SYSTEM_PATH_1_0="${gstPluginPath}"
            zig build test-protocol -Doptimize=safe -j"$NIX_BUILD_CORES"
            python3 tests/driver_install.py zig-out/bin/pico-connect-linux
            runHook postCheck
          '';

          installPhase = ''
            runHook preInstall
            install -Dm755 zig-out/bin/pico-connect-linux "$out/bin/pico-connect-linux"
            mkdir -p "$out/share/pico-connect-linux"
            cp -r zig-out/share/fish "$out/share/"
            install -m755 zig-out/lib/{driver_pico_linux,libpico_vulkan_layer}.so "$out/share/pico-connect-linux/"
            wrapProgram "$out/bin/pico-connect-linux" \
              --set PICO_CONNECT_DRIVER_DIR "$out/share/pico-connect-linux" \
              --prefix GST_PLUGIN_SYSTEM_PATH_1_0 : "${gstPluginPath}" \
              --prefix LD_LIBRARY_PATH : "/run/opengl-driver/lib" \
              --prefix PATH : "${lib.makeBinPath runtimeBins}"
            runHook postInstall
          '';

          meta = with lib; {
            description = "Open-source PICO Connect (v20.6.7) for Linux — DP-VR Direct Mode, SteamVR, Hand/Face/Eye Tracking";
            license = licenses.agpl3Plus;
            platforms = [ "x86_64-linux" ];
            mainProgram = "pico-connect-linux";
          };
        };

    in
    {
      packages.${system} = rec {
        pico-connect-linux = mkPicoConnect pkgs;
        default = pico-connect-linux;
      };

      nixosModules.default = { config, lib, pkgs, ... }:
        let
          cfg = config.programs.pico-connect-linux;
        in
        {
          options.programs.pico-connect-linux = {
            enable = lib.mkEnableOption "PICO Connect Linux server and SteamVR Direct-Mode driver";

            package = lib.mkOption {
              type = lib.types.package;
              default = mkPicoConnect pkgs;
              description = "The pico-connect-linux package to install.";
            };

            openFirewall = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Open TCP service port and UDP discovery/mDNS ports in the NixOS firewall.";
            };

            tcpPort = lib.mkOption {
              type = lib.types.port;
              default = 56137;
              description = "Default TCP service port advertised to PICO headsets (must match CLI --port).";
            };

            enableUdevRules = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Grant uaccess permissions for PICO USB bulk devices (VID 2d40 / 05c6:9101-9102) and /dev/uinput.";
            };
          };

          config = lib.mkIf cfg.enable {
            environment.systemPackages = [ cfg.package ];

            networking.firewall = lib.mkIf cfg.openFirewall {
              allowedTCPPorts = [ cfg.tcpPort ];
              # 5353: mDNS (_picoxrss2._tcp), 61375/61537/61735: PICO UDP broadcast discovery
              allowedUDPPorts = [ 5353 61375 61537 61735 ];
            };

            boot.kernelModules = lib.mkIf cfg.enableUdevRules [ "uinput" ];

            services.udev.extraRules = lib.mkIf cfg.enableUdevRules ''
              # PICO XR headsets (USB bulk streaming & DP-VR tracking/audio)
              SUBSYSTEM=="usb", ATTR{idVendor}=="2d40", MODE="0660", TAG+="uaccess"
              SUBSYSTEM=="usb", ATTR{idVendor}=="05c6", ATTR{idProduct}=="9101", MODE="0660", TAG+="uaccess"
              SUBSYSTEM=="usb", ATTR{idVendor}=="05c6", ATTR{idProduct}=="9102", MODE="0660", TAG+="uaccess"
              # Virtual mouse/keyboard injection for desktop streaming
              KERNEL=="uinput", MODE="0660", TAG+="uaccess"
            '';
          };
        };

      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          curl
          (python3.withPackages (p: [ p.protobuf p.dnspython ]))
          zig
          libdrm
          pulseaudio
          wlr-randr
          wf-recorder
          xrandr
          libei
          systemd
          iproute2
          util-linux
          avahi
          dbus
          pkgconf
          protobuf
          openvr
          vulkan-headers
          vulkan-loader
          ffmpeg-full
          pipewire
          gst_all_1.gstreamer
          gst_all_1.gst-plugins-base
          gst_all_1.gst-plugins-good
          gst_all_1.gst-plugins-bad
          gst_all_1.gst-plugins-ugly
          gst_all_1.gst-libav
          libusb1
        ] ++ mediaPcDeps pkgs;

        PROTOC = "${pkgs.protobuf}/bin/protoc";
        OPENVR_INCLUDE = "${pkgs.openvr}/include/openvr";
        VULKAN_INCLUDE = "${pkgs.vulkan-headers}/include";
      };
    };
}
