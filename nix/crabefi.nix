# CrabEFI package inlined from pending nixpkgs PR until upstreamed.
{
  lib,
  stdenv,
  fetchFromGitHub,
  symlinkJoin,
  removeReferencesTo,
  rustPackages_1_100 ? null,
  rustPackages,
  src ? fetchFromGitHub {
    owner = "ArthurHeymans";
    repo = "CrabEFI";
    rev = "afd21d725d52eba9be312d4f1aea260d98891b3d";
    hash = "sha256-aNmmnke6TWjN7RFDwNojcSiFXWC1Yo+93dCFxDKqHR4=";
  },
  cargoHash ? "sha256-Wh+k6Zg5GEzBold7okFAeyU83oO5zBpXdkgZGHJ7VZ0=",
  withUi ? false,
  extraFeatures ? [ ],
}:

let
  selectedRust = if rustPackages_1_100 != null then rustPackages_1_100 else rustPackages;
  inherit (selectedRust) cargo rustc rustPlatform;

  features = lib.optional withUi "ui" ++ extraFeatures;

  cargoFeatureFlags = lib.optionalString (
    features != [ ]
  ) " \\\n      --features ${lib.escapeShellArg (lib.concatStringsSep "," features)}";

  # -Z build-std needs rust-src in the rustc sysroot to compile core/alloc
  # for bare-metal x86_64-unknown-none.
  sysroot = symlinkJoin {
    name = "rustc-with-lib-src";
    paths = [ rustc.unwrapped ];
    postBuild = ''
      mkdir -p $out/lib/rustlib/src/rust
      ln -s ${rustPlatform.rustLibSrc} $out/lib/rustlib/src/rust/library
    '';
  };
  rustcWithLibSrc = rustc.override { inherit sysroot; };
in
stdenv.mkDerivation (finalAttrs: {
  pname = "crabefi";
  version = "0-unstable-2026-12-18";

  strictDeps = true;

  inherit src;

  cargoDeps = symlinkJoin {
    name = "${finalAttrs.pname}-${finalAttrs.version}-vendor";
    paths = [
      (rustPlatform.fetchCargoVendor {
        inherit (finalAttrs) pname version src;
        hash = cargoHash;
      })
    ];
    postBuild = ''
      cp -rsn ${rustPlatform.rustVendorSrc}/* $out/source-registry-0/
    '';
  };

  nativeBuildInputs = [
    cargo
    rustcWithLibSrc
    rustc.llvmPackages.lld
    rustPlatform.cargoSetupHook
    removeReferencesTo
  ];

  # -Z build-std requires nightly (or RUSTC_BOOTSTRAP=1 on stable rustc).
  env.RUSTC_BOOTSTRAP = 1;

  dontStrip = true;
  dontPatchELF = true;
  disallowedReferences = [ sysroot ];

  buildPhase = ''
    runHook preBuild

    cargo build \
      --package crabefi-coreboot \
      --release \
      --offline \
      --frozen \
      --target x86_64-unknown-none \
      -Z build-std=core,compiler_builtins,alloc \
      -Z build-std-features=compiler-builtins-mem${cargoFeatureFlags}

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    install -Dm644 target/x86_64-unknown-none/release/crabefi $out/share/crabefi/crabefi.elf

    runHook postInstall
  '';

  preFixup = ''
    remove-references-to -t ${sysroot} $out/share/crabefi/crabefi.elf
  '';

  passthru = {
    payload = "${finalAttrs.finalPackage}/share/crabefi/crabefi.elf";
  };

  meta = {
    description = "Minimal UEFI implementation in Rust as a coreboot payload";
    homepage = "https://github.com/ArthurHeymans/CrabEFI";
    license = with lib.licenses; [
      asl20
      mit
    ];
    platforms = [ "x86_64-linux" ];
  };
})
