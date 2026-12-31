{
  pkgs,
  crane,
  crabefi-src,
  withUi ? false,
  extraFeatures ? [ ],
}:
let
  inherit (pkgs) lib;

  toolchain = pkgs.rust-bin.fromRustupToolchainFile (crabefi-src + "/rust-toolchain.toml");
  craneLib = (crane.mkLib pkgs).overrideToolchain toolchain;

  cargoVendorDir = craneLib.vendorMultipleCargoDeps {
    cargoLockList = [
      "${crabefi-src}/Cargo.lock"
      "${toolchain}/lib/rustlib/src/rust/library/Cargo.lock"
    ];
  };

  features = lib.optional withUi "ui" ++ extraFeatures;

  cargoFeatureFlags = lib.optionalString (
    features != [ ]
  ) " --features ${lib.escapeShellArg (lib.concatStringsSep "," features)}";

  package = craneLib.buildPackage {
    pname = "crabefi";
    version = crabefi-src.shortRev or "unstable";
    src = crabefi-src;
    inherit cargoVendorDir;
    cargoArtifacts = null;

    CARGO_BUILD_TARGET = "x86_64-unknown-none";
    RUST_SRC_PATH = "${toolchain}/lib/rustlib/src/rust/library";
    cargoExtraArgs =
      "-p crabefi-coreboot --locked"
      + " -Z build-std=core,compiler_builtins,alloc"
      + " -Z build-std-features=compiler-builtins-mem"
      + cargoFeatureFlags;

    doCheck = false;
    dontStrip = true;
    strictDeps = true;

    postPatch = ''
      # Upstream ships a dangling convenience symlink.
      find . -maxdepth 1 -type l -name crabefi.org -delete
    '';

    installPhase = ''
      runHook preInstall
      install -Dm644 target/x86_64-unknown-none/release/crabefi \
        $out/lib/crabefi/crabefi.elf
      runHook postInstall
    '';

    passthru.payload = "${package}/lib/crabefi/crabefi.elf";
  };

  # The payload is built for x86_64-unknown-none, so its tests cannot run on
  # the build host. Run the host-target unit tests in a separate derivation.
  tests = craneLib.mkCargoDerivation {
    pname = "crabefi-tests";
    version = crabefi-src.shortRev or "unstable";
    src = crabefi-src;
    inherit cargoVendorDir;
    cargoArtifacts = null;

    RUST_SRC_PATH = "${toolchain}/lib/rustlib/src/rust/library";
    doInstallCargoArtifacts = false;

    postPatch = ''
      # Upstream ships a dangling convenience symlink.
      find . -maxdepth 1 -type l -name crabefi.org -delete
    '';

    buildPhaseCargoCommand = ''
      set -o pipefail
      cargo test --locked -p crabefi-coreboot --lib acpi::devices 2>&1 | tee acpi.log
      grep -q 'pci_intel_lpss_i2c1_resolves_goog0005 ... ok' acpi.log
      cargo test --locked -p crabefi-core --features tpm --lib tcg2 2>&1 | tee tcg2.log
      grep -q 'hardware_log_selection_accepts_subset_of_active_tpm_banks ... ok' tcg2.log
      cargo test --locked -p crabefi-hw --lib intel_lpss 2>&1 | tee lpss.log
      grep -q 'attach_i2c_succeeds_when_lpss_reset_is_released ... ok' lpss.log
    '';
  };
in
{
  inherit package tests;
}
