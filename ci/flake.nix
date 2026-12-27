{
  description = "Fast-evaluating branch integration and coreboot verification tooling flake";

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
          integrate-tests =
            pkgs.runCommand "integrate-tests"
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
                mkdir -p "$HOME" "$TMPDIR/ci"
                cp ${self}/integrate.py ${self}/test-integrate.sh ${self}/integrate.toml ${self}/verify-rom.py "$TMPDIR/ci/"
                chmod -R +w "$TMPDIR/ci"
                patchShebangs "$TMPDIR/ci"
                mypy --strict --cache-dir="$TMPDIR/mypy-cache" "$TMPDIR/ci/integrate.py"
                ruff check --cache-dir="$TMPDIR/ruff-cache" "$TMPDIR/ci/integrate.py"
                "$TMPDIR/ci/test-integrate.sh"
                python3 -m py_compile "$TMPDIR/ci/verify-rom.py"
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
