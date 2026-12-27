{
  description = "Fast-evaluating branch weaving and coreboot verification tooling flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs =
    {
      self,
      nixpkgs,
    }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
    in
    {
      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          loom-tests =
            pkgs.runCommand "loom-tests"
              {
                nativeBuildInputs = [
                  pkgs.git
                  pkgs.mypy
                  pkgs.python3
                  pkgs.ruff
                ];
              }
              ''
                export HOME="$TMPDIR/home"
                mkdir -p "$HOME" "$TMPDIR/loom"
                cp ${self}/weave.py ${self}/test-weave.sh ${self}/loom.toml ${self}/verify-rom.py "$TMPDIR/loom/"
                chmod -R +w "$TMPDIR/loom"
                patchShebangs "$TMPDIR/loom"
                mypy --strict --cache-dir="$TMPDIR/mypy-cache" "$TMPDIR/loom/weave.py"
                ruff check --cache-dir="$TMPDIR/ruff-cache" "$TMPDIR/loom/weave.py"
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
              pkgs.git
              pkgs.mypy
              pkgs.python3
              pkgs.ruff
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
