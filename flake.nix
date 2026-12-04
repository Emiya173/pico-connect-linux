{
  description = "Open-source PICO Connect (v20.6.7) for Linux — primarily built for PICO Space Pro (DP-VR Direct Mode, SteamVR, Hand/Face/Eye Tracking, Wayland PCH & GUI)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
      guiLibs = with pkgs; [
        libGL
        libxkbcommon
        wayland
        libx11
        libxcursor
        libxi
        libxrandr
        fontconfig
        vulkan-loader
      ];
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          rustc
          cargo
          rustfmt
          clippy
          gcc
          pkg-config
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
          noto-fonts-cjk-sans-static
          wqy_microhei
        ] ++ guiLibs;

        PROTOC = "${pkgs.protobuf}/bin/protoc";
        OPENVR_INCLUDE = "${pkgs.openvr}/include/openvr";
        VULKAN_INCLUDE = "${pkgs.vulkan-headers}/include";
        LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath guiLibs;
      };
    };
}
