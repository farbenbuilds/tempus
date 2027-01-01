{
  description = "tempus - a fast, light-weight, cross-platform asynchronous I/O library in Zig";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    flake-parts.url = "github:hercules-ci/flake-parts";
    zig-overlay.url = "github:mitchellh/zig-overlay";
    zig-overlay.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs @ {flake-parts, ...}:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];

      perSystem = {
        system,
        ...
      }: let
        isIntelDarwin = system == "x86_64-darwin";

        pkgs =
          if isIntelDarwin
          then inputs.nixpkgs-darwin.legacyPackages.${system}
          else inputs.nixpkgs.legacyPackages.${system};

        isLinux = pkgs.stdenv.hostPlatform.isLinux;
        pkgsMusl =
          if isLinux
          then pkgs.pkgsMusl
          else null;

        zig =
          if isIntelDarwin
          then (import inputs.zig-overlay {
            inherit pkgs;
            nixpkgs = inputs.nixpkgs-darwin;
            inherit system;
          })."0.17.1"
          else inputs.zig-overlay.packages.${system}."0.17.1";

        mkDevShell = packagePkgs:
          packagePkgs.mkShell {
            packages = [
              zig
              pkgs.zls
              pkgs.pre-commit
              pkgs.ripgrep
              pkgs.python3
            ];
          };
      in {
        _module.args.pkgs = pkgs;

        devShells =
          {
            default = mkDevShell pkgs;
          }
          // pkgs.lib.optionalAttrs isLinux {
            musl = mkDevShell pkgsMusl;
          };
      };
    };
}
