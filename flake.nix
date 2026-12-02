{
  description = "VIctory on NixOS: an FHS environment with the build toolchain and the libraries Proton's Wine loads";

  # Usage:
  #   nix develop                       # enter the environment, then ./setup.sh, ./run.sh play, ...
  #   nix run . -- ./run.sh play        # or run one command inside it
  #
  # Why an FHS environment rather than a plain dev shell:
  # - the scripts use #!/bin/bash and call each other directly;
  # - run.sh starts Proton's prebuilt wine, which expects a normal distro
  #   (/lib64/ld-linux-x86-64.so.2 and X11/Vulkan/audio libraries in /usr/lib);
  # - setup.sh builds Mesa and wineserver, which find their dependencies with pkg-config.

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = {nixpkgs, ...}: let
    system = "x86_64-linux";
    pkgs = nixpkgs.legacyPackages.${system};
    llvm = pkgs.llvmPackages;
    mingw = pkgs.pkgsCross.mingwW64.buildPackages;
    mcfgthreads = pkgs.pkgsCross.mingwW64.windows.mcfgthreads;
    winpthreads = pkgs.pkgsCross.mingwW64.windows.pthreads;

    # Proton: one Steam installed if env.sh finds it (~/.local/share/Steam),
    # else GE-Proton from nixpkgs (BSD-3, binary cache). Without Steam, or
    # with a Steam that never downloaded a Proton, there is none to find, so
    # the fallback is fetched only then: its store path is used without
    # making it a dependency of the environment, which saves 1.6 GB wherever
    # a Proton is already installed.
    proton = builtins.unsafeDiscardStringContext pkgs.proton-ge-bin.steamcompattool.outPath;
    protonDrv = builtins.unsafeDiscardStringContext pkgs.proton-ge-bin.drvPath;
    protonFallback = ''
      # Only in the repository root, only if nobody chose a Proton, and only
      # if env.sh (which reads run.conf) would find none.
      if [ -z "''${PROTON:-}" ] && [ -f ./env.sh ] && [ -f ./.victory-root ] &&
         [ -z "$( (source ./env.sh >/dev/null 2>&1; echo "''${PROTON_DIR:-}") )" ]; then
        if [ ! -d ${proton} ]; then
          echo "victory-env: no Proton found; fetching GE-Proton from nixpkgs" >&2
        fi
        mkdir -p local/nix
        # The GC root in local/ keeps it from being garbage-collected.
        if nix-store --realise ${proton} --add-root local/nix/ge-proton >/dev/null 2>&1 ||
           nix-store --realise ${protonDrv} --add-root local/nix/ge-proton >/dev/null 2>&1; then
          export PROTON=${proton}
        else
          echo "victory-env: could not fetch GE-Proton; set PROTON= in run.conf" >&2
        fi
      fi
    '';
    # vkd3d's IDL compiler, without the rest of Wine: a wine on PATH would
    # be picked up by env.sh and setup.sh in place of a real one.
    widl = pkgs.writeShellScriptBin "widl" ''
      exec ${pkgs.wine64Packages.minimal}/bin/widl "$@"
    '';

    # What the environment runs. With a command (nix run . -- ./setup.sh) it
    # just runs it. As an interactive shell (nix develop, or nix run . alone)
    # in a checkout with no run.conf yet, it first asks where the game dump is
    # and writes GAME= to run.conf. Nix evaluation cannot read a terminal, so
    # this is a shell script, run each time the environment starts.
    #
    # writeShellApplication would do, but its bash is built without readline,
    # so `read -e` gets no tab completion: the same thing on bashInteractive,
    # with its strict mode and its checks.
    shell = pkgs.writeTextFile {
      name = "victory-shell";
      executable = true;
      destination = "/bin/victory-shell";
      checkPhase = ''
        ${pkgs.stdenv.shellDryRun} "$target"
        ${pkgs.shellcheck}/bin/shellcheck "$target"
      '';
      text = ''
        #!${pkgs.bashInteractive}/bin/bash
        set -o errexit
        set -o nounset
        set -o pipefail

        ask_for_dump() {
          # The checkout this was started in (or below).
          local root=$PWD
          until [ -f "$root/.victory-root" ]; do
            [ "$root" = / ] && return 0
            root=$(dirname "$root")
          done
          [ -e "$root/run.conf" ] && return 0

          echo "victory: no run.conf yet. Where is your game dump?"
          echo "  (the folder with game_scarlett_master.exe; leave empty to skip)"
          local dir
          while true; do
            read -r -e -p "dump> " dir || { echo; return 0; }
            [ -z "$dir" ] && { echo "victory: skipped; write GAME=/path/to/dump in $root/run.conf later"; return 0; }
            # read does not expand ~; these patterns match the literal one typed
            # shellcheck disable=SC2088
            case $dir in "~") dir=$HOME ;; "~/"*) dir=$HOME/''${dir#"~/"} ;; esac
            if [ ! -d "$dir" ]; then
              echo "victory: $dir is not a folder"
              continue
            fi
            dir=$(cd "$dir" && pwd -P)
            if [ ! -f "$dir/game_scarlett_master.exe" ]; then
              local yn
              read -r -p "victory: $dir has no game_scarlett_master.exe. Use it anyway? [y/N] " yn || yn=
              case $yn in [yY]*) ;; *) continue ;; esac
            fi
            break
          done
          # run.conf is read by bash (env.sh): quote it as bash would.
          printf 'GAME=%q\n' "$dir" > "$root/run.conf"
          echo "victory: wrote $root/run.conf"
        }

        if [ "$#" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
          ask_for_dump
          # The profile's prompt does not survive this non-interactive shell.
          export PS1='victory-env-fhsenv:\u@\h:\w\$ '
        fi
        exec bash "$@"
      '';
    };

    env = pkgs.buildFHSEnv {
      name = "victory-env";

      # 64-bit only: tools and build dependencies.
      targetPkgs = p:
        (with p; [
          # setup.sh's checklist
          bashInteractive
          git
          curl
          unzip
          gnutar
          xz
          python3
          pkg-config
          ninja
          glslang
          gnumake
          flex
          bison
          util-linux # unshare, mount
          systemd # systemd-run
          rustup # honours rust-toolchain.toml (1.98.1 + the msvc target)
          gcc # host C compiler: Mesa, wineserver, cargo build scripts

          # Mesa (RADV only, no LLVM) headers and pkg-config files
          libdrm
          wayland
          wayland-protocols
          wayland-scanner
          libxkbcommon
          libdisplay-info
          zlib
          zstd
          expat
          elfutils
          libxml2
          xorgproto
          libxshmfence
          libxxf86vm

          # run.sh helpers
          gawk
          procps
          pulseaudio # pactl, for MUTE=1
        ])
        ++ [
          # The Windows (msvc) side of the build. Unwrapped clang: the wrapped
          # one has no clang-cl and would add Linux flags to Windows compiles.
          llvm.clang-unwrapped # clang-cl
          llvm.lld # lld-link
          llvm.llvm # llvm-lib
          # vkd3d-proton is built with MinGW.
          mingw.gcc # x86_64-w64-mingw32-gcc/g++
          mingw.binutils # x86_64-w64-mingw32-strip
          widl
        ];

      # 64- and 32-bit: what Proton's wine and the game load at run time.
      multiPkgs = p:
        with p; [
          vulkan-loader
          libGL
          libdrm
          libx11
          libxext
          libxcursor
          libxi
          libxrandr
          libxrender
          libxfixes
          libxcomposite
          libxinerama
          libxxf86vm
          libxcb
          libxkbcommon
          wayland
          freetype
          fontconfig
          alsa-lib
          libpulseaudio
          dbus
          udev
          gnutls
          libusb1 # wineusb
          zlib
          # No SDL on purpose. nixpkgs' SDL2 is sdl2-compat over an SDL3 that
          # links libxkbcommon >= 1.10 outright. env.sh puts Proton's library
          # folder, with an older libxkbcommon, on LD_LIBRARY_PATH, which
          # outranks SDL3's own runpath: SDL3 fails to load and sdl2-compat
          # takes winebus (controllers) down with it. Without SDL, winebus
          # uses its udev (hidraw/evdev) backend instead.
        ];

      # Proton's wine is the classic 32+64-bit build (lib/wine/i386-unix), so
      # the run-time libraries are needed in both widths.
      multiArch = true;

      # Headers and .pc files for the build.
      extraOutputsToInstall = ["dev"];

      # nixpkgs' MinGW gcc uses mcfgthread for C++ threads, and vkd3d-proton
      # links -lpthread (winpthreads); outside a nixpkgs cross build nothing
      # tells the compiler wrapper where either is. Both are linked statically,
      # so the DLLs built need no extra DLL at run time.
      profile = ''
        export PKG_CONFIG_PATH=/usr/lib/pkgconfig:/usr/share/pkgconfig
        ${protonFallback}
        export NIX_CFLAGS_COMPILE_x86_64_w64_mingw32="-isystem ${mcfgthreads.dev}/include"
        export NIX_LDFLAGS_x86_64_w64_mingw32="-L${mcfgthreads}/lib -L${winpthreads}/lib"
      '';

      # systemd-run --scope hands systemd its own pid: keep the host's pid
      # namespace so that pid means what systemd thinks it does.
      unsharePid = false;

      runScript = "${shell}/bin/victory-shell";
    };
  in {
    packages.${system}.default = env;
    # env.env would start the sandbox without runScript (so without the
    # run.conf prompt). Start it the way `nix run .` does instead, minus what
    # nix develop exports for building derivations: NIX_LDFLAGS alone would
    # add a bogus -rpath to every link made inside.
    devShells.${system}.default = pkgs.mkShellNoCC {
      shellHook = ''
        exec env \
          -u NIX_CFLAGS_COMPILE -u NIX_LDFLAGS -u NIX_ENFORCE_NO_NATIVE \
          -u NIX_NO_SELF_RPATH -u SOURCE_DATE_EPOCH -u CONFIG_SHELL \
          -u TMPDIR -u TMP -u TEMP -u TEMPDIR \
          -u out -u outputs -u prefix -u mesonFlags -u cmakeFlags -u configureFlags \
          ${env}/bin/victory-env
      '';
    };
  };
}
