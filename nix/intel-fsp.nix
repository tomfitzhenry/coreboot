# Intel FSP package inlined from pending nixpkgs PR until upstreamed.
{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "intel-fsp";
  version = "0-unstable-2026-09-15";

  strictDeps = true;

  src = fetchFromGitHub {
    owner = "intel";
    repo = "FSP";
    rev = "98426bfd958eb7397c474ff5d440dc9a1d146215";
    hash = "sha256-hh6h4ZoV1CpY2xq7JFHk5foVLUgfZqPy6Gu1vVQ3LAY=";
  };

  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -r . "$out/"
    runHook postInstall
  '';

  meta = {
    description = "Intel Firmware Support Package (FSP) binaries and headers";
    homepage = "https://github.com/intel/FSP";
    license = lib.licenses.unfreeRedistributableFirmware;
    platforms = lib.platforms.all;
  };
})
