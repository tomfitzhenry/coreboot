# Minimal buildCoreboot helper inlined from pending nixpkgs PR until upstreamed.
{
  lib,
  stdenv,
  fetchgit,
  coreboot-toolchain,
  pkg-config,
  python3,
}:

let
  defaultVersion = "26.12";

  # cbfstool links against vboot's host library, so every coreboot build needs it.
  corebootVboot = fetchgit {
    url = "https://review.coreboot.org/vboot.git";
    rev = "f691f7675d46c8f4726146803543a095b68477c5";
    hash = "sha256-x+t+Ps0bpL+5d9n5PDveKIAL3JqEa1ZOLBu1FggVm5g=";
  };

  renderValue =
    value:
    if lib.isBool value then
      if value then "y" else "n"
    else if lib.isInt value then
      toString value
    else if value == "y" || value == "n" then
      value
    else if builtins.match "0x[0-9a-fA-F]+" value != null then
      value
    else
      ''"${value}"'';

  configName = name: if lib.hasPrefix "CONFIG_" name then name else "CONFIG_${name}";
in
lib.makeOverridable (
  {
    src,
    version ? defaultVersion,
    pname ? null,
    defconfig ? null,
    defconfigFile ? null,
    config ? { },
    files ? { },
    filesToInstall ? [ "build/coreboot.rom" ],
    installDir ? "$out",
    extraNativeBuildInputs ? [ ],
    extraMakeFlags ? [ ],
    extraMeta ? { },
    ...
  }@args:
  assert lib.asserts.assertMsg (
    !(defconfig != null && defconfigFile != null)
  ) "buildCoreboot: pass at most one of defconfig or defconfigFile";
  let
    allFiles = {
      "3rdparty/vboot" = corebootVboot;
    }
    // files;
  in
  stdenv.mkDerivation (
    {
      pname =
        if pname != null then
          pname
        else
          "coreboot-${if defconfig != null then defconfig else "custom"}";
      inherit version src;

      strictDeps = true;

      nativeBuildInputs = [
        coreboot-toolchain.i386
        pkg-config
        python3
      ]
      ++ extraNativeBuildInputs;

      enableParallelBuilding = true;
      dontStrip = true;
      dontPatchELF = true;

      postPatch = ''
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (path: v: ''
            mkdir -p "$(dirname ${lib.escapeShellArg path})"
            cp -rT --no-preserve=mode "${v}" ${lib.escapeShellArg path}
          '') allFiles
        )}
        patchShebangs util/xcompile/xcompile
        patchShebangs util/genbuild_h/genbuild_h.sh
        if [ -f util/chromeos/gen_test_hwid.sh ]; then
          patchShebangs util/chromeos/gen_test_hwid.sh
        fi
      '';

      configurePhase = ''
        runHook preConfigure

        ${
          if defconfigFile != null then
            ''install -m 0644 "${defconfigFile}" .config''
          else if defconfig != null then
            "cp configs/config.${defconfig} .config"
          else
            ": > .config"
        }

        ${lib.optionalString
          (lib.any (name: lib.hasPrefix "CONFIG_PAYLOAD_" (configName name)) (lib.attrNames config))
          ''
            sed -i -e '/^CONFIG_PAYLOAD_NONE=y$/d' .config
          ''
        }

        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            name: value:
            "printf '%s\\n' ${lib.escapeShellArg "${configName name}=${renderValue value}"} >> .config"
          ) config
        )}

        make olddefconfig

        runHook postConfigure
      '';

      makeFlags = [
        "BUILD_TIMELESS=1"
        "CONFIG_ANY_TOOLCHAIN=y"
      ]
      ++ extraMakeFlags;

      installPhase = ''
        runHook preInstall
        mkdir -p "${installDir}"
        cp ${lib.escapeShellArgs filesToInstall} "${installDir}"
        runHook postInstall
      '';

      meta = {
        homepage = "https://www.coreboot.org";
        description = "Coreboot firmware";
        license = lib.licenses.gpl2Only;
        platforms = [
          "x86_64-linux"
          "i686-linux"
        ];
      }
      // extraMeta;
    }
    // removeAttrs args [
      "version"
      "src"
      "pname"
      "defconfig"
      "defconfigFile"
      "config"
      "files"
      "filesToInstall"
      "installDir"
      "extraNativeBuildInputs"
      "extraMakeFlags"
      "extraMeta"
    ]
  )
)
