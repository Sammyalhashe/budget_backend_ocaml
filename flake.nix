{
  description = "Budget Backend OCaml";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    wallet-watcher = {
      url = "github:Sammyalhashe/wallet-watcher";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, flake-utils, ... }@inputs:
    let
      walletWatcher = inputs."wallet-watcher";
    in
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ walletWatcher.overlays.default ];
        };
      in
      {
        packages.default = pkgs.stdenv.mkDerivation {
          name = "budget-backend";
          src = ./.;
          buildInputs =
            (with pkgs.ocamlPackages; [
              ocaml
              dune_3
              findlib
              dream
              yojson
              cohttp-lwt
              cohttp-lwt-unix
              lwt_ppx
              jose
              wallet_watcher
              caqti
              caqti-lwt
              caqti-driver-sqlite3
              lwt
              lambda-term
            ])
            ++ [
              pkgs.sops
              pkgs.sqlite
            ];
          buildPhase = "dune build";
          installPhase = ''
            mkdir -p $out/bin
            cp _build/default/src/main.exe _build/default/bin/tui.exe $out/bin/
          '';
        };
      }
    )
    // {
      nixosModules.default = { pkgs, ... }: {
        imports = [ ./nixos-module.nix ];
        services.budget-backend.package =
          self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      };
    };
}
