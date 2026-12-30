{
  description =
    "Haskell clients for Cardano node mini-protocols (N2C + N2N)";
  nixConfig = {
    extra-substituters = [ "https://cache.iog.io" ];
    extra-trusted-public-keys =
      [ "hydra.iohk.io:f/Ea+s+dFdN+3Y/G+FDgSq+a5NEWhJGzdjvKNGv0/EQ=" ];
  };
  inputs = {
    haskellNix = {
      url =
        "github:input-output-hk/haskell.nix/8b447d7f57d62fab9249f79bb916bc891e29b9d0";
      inputs.hackage.follows = "hackageNix";
    };
    hackageNix = {
      url = "github:input-output-hk/hackage.nix/b6b4aa4bd699f743238da45c7f43da5a26a822f7";
      flake = false;
    };
    nixpkgs.follows = "haskellNix/nixpkgs-unstable";
    lintNixpkgs.url =
      "github:NixOS/nixpkgs/647e5c14cbd5067f44ac86b74f014962df460840";
    flake-parts.url = "github:hercules-ci/flake-parts";
    iohkNix = {
      url =
        "github:input-output-hk/iohk-nix/f444d972c301ddd9f23eac4325ffcc8b5766eee9";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    CHaP = {
      url =
        "github:intersectmbo/cardano-haskell-packages/e8a483522ee73c8c9493ea6055553e5c2532e66b";
      flake = false;
    };
    mkdocs.url = "github:paolino/dev-assets?dir=mkdocs";
    # the commit is in flake.lock; Dependabot moves it, with the workflows' pins
    dev-assets.url = "github:paolino/dev-assets";
    cardano-node = {
      url = "github:IntersectMBO/cardano-node/11.3.0";
    };
    bundlers = {
      url = "github:NixOS/bundlers";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ self, nixpkgs, lintNixpkgs, flake-parts, haskellNix
    , hackageNix, iohkNix, CHaP, mkdocs, cardano-node, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "x86_64-linux" "aarch64-darwin" ];
      perSystem = { system, ... }:
        let
          pkgs = import nixpkgs {
            overlays = [
              iohkNix.overlays.crypto
              haskellNix.overlay
              iohkNix.overlays.haskell-nix-crypto
              iohkNix.overlays.cardano-lib
            ];
            inherit system;
          };
          lintPkgs = import lintNixpkgs { inherit system; };
          lib = pkgs.lib;
          indexState = "2026-03-26T20:21:33Z";
          indexTool = { index-state = indexState; };
          fix-libs = { lib, pkgs, ... }: {
            packages.cardano-crypto-praos.components.library.pkgconfig =
              lib.mkForce [ [ pkgs.libsodium-vrf ] ];
            packages.cardano-crypto-class.components.library.pkgconfig =
              lib.mkForce
                [ [ pkgs.libsodium-vrf pkgs.secp256k1 pkgs.libblst ] ];
            packages.cardano-lmdb.components.library.pkgconfig =
              lib.mkForce [ [ pkgs.lmdb ] ];
            packages.cardano-ledger-binary.components.library.doHaddock =
              lib.mkForce false;
            packages.plutus-core.components.library.doHaddock =
              lib.mkForce false;
            packages.plutus-ledger-api.components.library.doHaddock =
              lib.mkForce false;
            packages.plutus-tx.components.library.doHaddock =
              lib.mkForce false;
          } // lib.optionalAttrs (system == "x86_64-linux") {
            packages.blockio-uring.components.library.pkgconfig =
              lib.mkForce [ [ pkgs.liburing ] ];
          };
          project = pkgs.haskell-nix.cabalProject' {
            name = "cardano-node-clients";
            src = ./.;
            compiler-nix-name = "ghc9123";
            shell = {
              withHoogle = true;
              tools = {
                cabal = indexTool;
              };
              buildInputs = [
                lintPkgs.haskellPackages.cabal-fmt
                lintPkgs.haskellPackages.fourmolu
                lintPkgs.haskellPackages.hlint
                pkgs.just
                pkgs.mkdocs
                pkgs.curl
                pkgs.cacert
                pkgs.lmdb
                pkgs.liburing
                mkdocs.packages.${system}.from-nixpkgs
                cardano-node.packages.${system}.cardano-node
              ];
              shellHook = ''
                export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
              '';
            };
            modules = [ fix-libs ];
            inputMap = {
              "https://chap.intersectmbo.org/" = CHaP;
            };
          };
          components = project.hsPkgs.cardano-node-clients.components;
          packageVersion =
            let
              versionLines =
                builtins.filter (lib.hasPrefix "version:")
                  (lib.splitString "\n"
                    (builtins.readFile ./cardano-node-clients.cabal));
            in
            builtins.elemAt
              (builtins.match
                "version:[[:space:]]*([^[:space:]]+)"
                (builtins.head versionLines))
              0;
          sourceRevision =
            self.shortRev or (self.dirtyShortRev or "dirty");
          devArtifactVersion = "${packageVersion}-${sourceRevision}";
          # AppImage, DEB and RPM of utxo-indexer, from the shared packaging of
          # paolino/dev-assets: the DEB and the RPM install under
          # /opt/utxo-indexer, writable by root alone.
          mkLinuxRelease = extraArgs:
            inputs.dev-assets.lib.mkLinuxArtifacts ({
              inherit pkgs system;
              executableName = "utxo-indexer";
              version = packageVersion;
              glibcPackage = components.exes.utxo-indexer;
              bundlers = inputs.bundlers;
            } // extraArgs);
          linuxReleasePackages = lib.optionalAttrs pkgs.stdenv.isLinux {
            linux-release-artifacts = mkLinuxRelease { };
            linux-dev-release-artifacts =
              mkLinuxRelease { artifactVersion = devArtifactVersion; };
            # no musl tarball is released, so none is looked for
            linux-artifact-smoke = inputs.dev-assets.lib.mkLinuxArtifactSmoke {
              inherit pkgs system;
              artifacts = [ "appimage" "deb" "rpm" ];
            };
          };
          # The fault-check runner built from a patched copy of the
          # source; used only by the fault checks, never by a package.
          faultRunner = faultSrc:
            (project.appendModule {
              modules = [{
                packages.cardano-node-clients.src = lib.mkForce faultSrc;
              }];
            }).hsPkgs.cardano-node-clients.components.tests.fault-check;
          checkSuite = import ./nix/checks.nix {
            inherit pkgs components lintPkgs faultRunner;
            cardanoNode = cardano-node.packages.${system}.cardano-node;
            src = ./.;
          };
          checkApps = import ./nix/apps.nix {
            inherit pkgs;
            inherit (checkSuite) scripts;
          };
        in {
          packages = {
            default = components.exes.utxo-indexer;
            cardano-adversary = components.exes.cardano-adversary;
            devnet-genesis = pkgs.runCommand "devnet-genesis" {} ''
              cp -r ${./e2e-test/genesis} $out
            '';
            devnet-genesis-protocol-11 = pkgs.runCommand "devnet-genesis-protocol-11" {} ''
              cp -r ${./e2e-test/genesis-protocol-11} $out
            '';
            utxo-indexer = components.exes.utxo-indexer;
          } // linuxReleasePackages;
          checks = checkSuite.checks;
          apps = checkApps // {
            default = {
              type = "app";
              program = "${components.exes.utxo-indexer}/bin/utxo-indexer";
            };
            utxo-indexer = {
              type = "app";
              program = "${components.exes.utxo-indexer}/bin/utxo-indexer";
            };
            cardano-adversary = {
              type = "app";
              program =
                "${components.exes.cardano-adversary}/bin/cardano-adversary";
            };
          } // lib.optionalAttrs pkgs.stdenv.isLinux {
            linux-artifact-smoke = {
              type = "app";
              program =
                "${linuxReleasePackages.linux-artifact-smoke}/bin/linux-artifact-smoke";
            };
          };
          devShells.default = project.shell;
        };
    };
}
