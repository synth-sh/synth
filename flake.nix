{
  description = "synth";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/ffb3c9b700e759be2ef13237c9d8f953b32a1e46";
    flake-utils.url = "github:numtide/flake-utils/cd489559845d81f673a12885576016c65cbe9363";

    zig = {
      url = "github:mitchellh/zig-overlay/ab9e26090f49f81f3ed4737b817999011ea176a4";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    zls = {
      url = "github:zigtools/zls/542462c4ddf045493fa9ca028ee6bc3f38b2754a";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      flake-utils,
      nixpkgs,
      zig,
      zls,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
      in
      {
        devShells.default = pkgs.mkShell {
          buildInputs = [
            zig.packages.${system}."0.17.1"
            zls.packages.${system}.zls
          ];
        };
      }
    );
}
