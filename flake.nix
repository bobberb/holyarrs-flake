{
  description = "HolyArrs package and NixOS module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAll (pkgs: rec {
        holyarrs = pkgs.callPackage ./package.nix { };
        default = holyarrs;
      });

      overlays.default = final: _: { holyarrs = final.callPackage ./package.nix { }; };

      nixosModules = rec {
        holyarrs = ./module.nix;
        default = holyarrs;
      };

      checks = forAll (pkgs: {
        package = self.packages.${pkgs.stdenv.hostPlatform.system}.holyarrs;
        assertions = import ./checks-assertions.nix {
          inherit pkgs;
          module = self.nixosModules.holyarrs;
        };
        nixos = pkgs.testers.runNixOSTest (import ./test.nix { module = self.nixosModules.holyarrs; });
      });

      formatter = forAll (pkgs: pkgs.nixfmt-tree);
    };
}
