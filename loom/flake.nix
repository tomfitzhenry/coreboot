{
  description = "Fast-evaluating git-loom and coreboot verification tooling flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    git-loom-src = {
      url = "github:narnaud/git-loom/v1.1.0";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      git-loom-src,
    }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          git-loom = pkgs.rustPlatform.buildRustPackage {
            pname = "git-loom";
            version = "1.1.0";
            src = git-loom-src;
            cargoLock.lockFile = "${git-loom-src}/Cargo.lock";
            nativeBuildInputs = [
              pkgs.pkg-config
              pkgs.git
            ];
            buildInputs = [
              pkgs.openssl
              pkgs.zlib
            ];
            doCheck = false;
            meta = {
              description = "Weave stacked Git branches into an integration branch";
              homepage = "https://github.com/narnaud/git-loom";
              mainProgram = "git-loom";
            };
          };
        in
        {
          inherit git-loom;
          default = git-loom;
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          git-loom = self.packages.${system}.git-loom;
        in
        {
          loom-tests =
            pkgs.runCommand "loom-tests"
              {
                nativeBuildInputs = [
                  git-loom
                  pkgs.git
                  pkgs.python3
                ];
              }
              ''
                export HOME="$TMPDIR/home"
                mkdir -p "$HOME" "$TMPDIR/loom"
                cp ${self}/weave.sh ${self}/test-weave.sh ${self}/loom.toml ${self}/verify-rom.py "$TMPDIR/loom/"
                chmod -R +w "$TMPDIR/loom"
                patchShebangs "$TMPDIR/loom"
                "$TMPDIR/loom/test-weave.sh"
                python3 -m py_compile "$TMPDIR/loom/verify-rom.py"
                python3 -c '
                import tomllib
                with open("${self}/loom.toml", "rb") as f:
                    cfg = tomllib.load(f)
                assert cfg.get("base") == "26.12", f"unexpected base: {cfg.get('base')}"
                assert cfg.get("integration_branch") == "lab/integration"
                assert cfg.get("upstream_url") == "https://review.coreboot.org/coreboot"
                names = [b["name"] for b in cfg.get("branch", [])]
                assert "local-ci" in names, "missing local-ci branch"
                assert len(names) >= 2, "expected at least one feature branch plus local-ci"
                print("Manifest validated:", len(names), "branches on", cfg["base"])
                '
                touch "$out"
              '';
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages = [
              self.packages.${system}.git-loom
              pkgs.git
              pkgs.python3
              pkgs.cbfstool
              pkgs.flashrom
              pkgs.ifdtool
              pkgs.vboot_reference
            ];
          };
        }
      );
    };
}
