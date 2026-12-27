{
  description = "Renux, a native Linux client for Rex";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  # `self.submodules` is ignored for `github:` refs (NixOS/nix#13571), so Ghostty is its own input.
  # Keep this revision at the third_party/ghostty gitlink; `nix develop` warns when they differ.
  inputs.ghostty = {
    url = "github:ghostty-org/ghostty/e95bed63330cc921f3cf2fe3d14e024396b09d43";
    flake = false;
  };

  outputs = { self, nixpkgs, ghostty }:
    let
      forLinux = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      version =
        let found = builtins.match ".*[[:space:]]\\.version[[:space:]]*=[[:space:]]*\"([^\"]+)\".*" (builtins.readFile ./build.zig.zon);
        in if found == null then throw "flake.nix can't find .version in build.zig.zon" else builtins.head found;
    in {
      packages = forLinux (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          python = pkgs.python3.withPackages (p: [ p.msgpack ]);
        in rec {
          default = renux;
          renux = pkgs.stdenv.mkDerivation {
            pname = "renux";
            inherit version;
            src = self;
            postPatch = ''
              mkdir -p third_party
              rm -rf third_party/ghostty
              ln -s ${ghostty} third_party/ghostty
            '';
            nativeBuildInputs = with pkgs; [ zig_0_17 pkg-config wrapGAppsHook4 ];
            buildInputs = with pkgs; [
              gtk4 libadwaita librsvg poppler md4c tree-sitter libepoxy fontconfig glib-networking
              wlroots_0_20 wayland wayland-protocols libxkbcommon libx11 glib libdrm pixman libjpeg libpng python
            ];
            preFixup = ''
              # Rex can reuse the same interpreter through the system or profile symlink after upgrades.
              ln -s ${python}/bin/python3 "$out/share/renux/rex_blocks/python3"
              # Both are fallbacks: a Rex server that Renux starts hands this PATH to every shell.
              gappsWrapperArgs+=(--suffix PATH : "${python}/bin" --suffix PATH : "${pkgs.chromium}/bin")
            '';
            # Ghostty's package set also provides gobject; build.zig.zon must keep Ghostty's URL and hash.
            zigBuildFlags = [
              "--system" "${pkgs.callPackage (ghostty + "/deps/packages.nix") {}}"
              # wlroots includes protocol headers, but wayland-protocols.pc has no Cflags.
              "--search-prefix" "${pkgs.wayland-protocols}"
              "-Doptimize=ReleaseFast" "-Dall"
            ];
            meta = {
              description = "Native Linux client for Rex";
              homepage = "https://github.com/zenodea/renux";
              license = pkgs.lib.licenses.asl20;
              platforms = pkgs.lib.platforms.linux;
              mainProgram = "renux";
            };
          };
        });
      # The unit tests, apart from the package so that installing Renux never waits for them.
      checks = forLinux (system:
        let pkgs = nixpkgs.legacyPackages.${system}; in {
          tests = self.packages.${system}.renux.overrideAttrs (old: {
            pname = "renux-tests";
            dontBuild = true;
            doCheck = true;
            # Not the package's ReleaseFast, which leaves out the safety checks.
            zigCheckFlags = pkgs.lib.remove "-Doptimize=ReleaseFast" old.zigBuildFlags;
            # Settings and fonts need a home folder and a font in the build sandbox.
            preCheck = "export HOME=$TMPDIR";
            FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
            installPhase = "touch $out";
            dontFixup = true;
          });
        });
      devShells = forLinux (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          inputsFrom = [ self.packages.${system}.renux ];
          shellHook = ''
            if gitlink=$(git rev-parse -q --verify HEAD:third_party/ghostty 2>/dev/null) && [ "$gitlink" != ${ghostty.rev} ]; then
              echo "warning: flake.nix pins Ghostty ${ghostty.rev}, but the third_party/ghostty gitlink is $gitlink" >&2
            fi
          '';
        };
      });
    };
}
