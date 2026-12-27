{
  description = "Coreboot 26.12 + CrabEFI UEFI firmware for HP Elite Dragonfly Chromebook (redrix) and QEMU Q35";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # LPSS I2C touchpad + TPM2 measured boot fixes; switch to ArthurHeymans/CrabEFI once merged.
    # Overriding src without cargoDeps requires Cargo.lock to match nix/crabefi.nix.
    crabefi-src = {
      url = "github:tomfitzhenry/CrabEFI/feat/intel-lpss-i2c";
      flake = false;
    };
    git-loom-src = {
      url = "github:narnaud/git-loom/v1.1.0";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      crabefi-src,
      git-loom-src,
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        # Allow only redistributable Intel firmware blobs required by Alder Lake-P.
        config.allowUnfreePredicate =
          pkg:
          builtins.elem (pkg.pname or "") [
            "intel-fsp"
            "microcode-intel"
          ];
      };
      inherit (pkgs) lib;

      buildCoreboot = pkgs.callPackage ./nix/build-coreboot.nix { };
      crabefiBase = pkgs.callPackage ./nix/crabefi.nix {
        src = crabefi-src;
      };
      intelFsp = pkgs.callPackage ./nix/intel-fsp.nix { };
      microcodeIntelRaw =
        if pkgs.microcode-intel ? raw then
          pkgs.microcode-intel.raw
        else
          (pkgs.microcode-intel.overrideAttrs (old: {
            outputs = (old.outputs or [ "out" ]) ++ [ "raw" ];
            postInstall = (old.postInstall or "") + ''
              mkdir -p "$raw"
              cp -r intel-ucode intel-ucode-with-caveats "$raw/"
            '';
          })).raw;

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
          pkgs.libgit2
          pkgs.openssl
          pkgs.zlib
        ];
        doCheck = false;
      };

      crabefiWithLpss =
        withUi: if withUi then crabefiBase.override { withUi = true; } else crabefiBase;

      # Shared CrabEFI + CFR config exercised on both redrix and QEMU Q35.
      commonUefiConfig = withUi: {
        PAYLOAD_ELF = true;
        PAYLOAD_IS_UEFI = true;
        PAYLOAD_FILE = (crabefiWithLpss withUi).payload;
        DRIVERS_OPTION_CFR = true;
      };

      mkRedrix = lib.makeOverridable (
        {
          vpdBin ? null,
          vbtBin ? null,
          withUi ? false,
          debugSerial ? true,
          extraConfig ? { },
        }:
        (buildCoreboot {
          src = self;
          defconfig = null;
          defconfigFile = null;
          pname = "coreboot-google-redrix";
          patches = [ ];
          files = {
            "3rdparty/fsp" = intelFsp;
            "3rdparty/intel-microcode" = microcodeIntelRaw;
          };
          extraNativeBuildInputs = lib.optional (vpdBin != null) pkgs.cbfstool;

          config =
            commonUefiConfig withUi
            // {
              VENDOR_GOOGLE = true;
              BOARD_GOOGLE_REDRIX = true;
              CHROMEOS = true;
              VBOOT = true;
              VBOOT_SLOTS_RW_AB = true;
              # brya unconditionally selects VBOOT_EARLY_EC_SYNC; without ecrw.hash in CBFS,
              # EC software sync must be disabled in GBB to avoid recovery 0x22.
              GBB_FLAG_DISABLE_EC_SOFTWARE_SYNC = true;
              # Alder Lake Kconfig selects VBOOT_VBNV_CMOS + VBOOT_VBNV_CMOS_BACKUP_TO_FLASH.
              EC_GOOGLE_CHROMEEC_FIRMWARE_EXTERNAL = false;
              CPU_MICROCODE_CBFS_DEFAULT_BINS = true;
              FSP_USE_REPO = true;
              RUN_FSP_GOP = true;
              GENERIC_LINEAR_FRAMEBUFFER = true;
              HAVE_IFD_BIN = false;
              HAVE_ME_BIN = false;
              FMDFILE = "${./redrix-vboot.fmd}";
              SMMSTORE = true;
              SMMSTORE_SIZE = "0x80000";
              BOOTMEDIA_SMM_BWP = false;
              DRIVERS_EFI_VARIABLE_STORE = true;
              # Required when CHROMEOS=y, which otherwise picks USE_CBFS_FILE_OPTION_BACKEND.
              USE_UEFI_VARIABLE_STORE = true;
              VPD = true;
              SMBIOS_SERIAL_FROM_VPD = true;
              PCIEXP_HOTPLUG_IO = "0x2000";
              PCIEXP_HOTPLUG_PREFETCH_MEM = "0x100000000";
              TPM_MEASURED_BOOT = true;
              TPM_LOG_TPM2 = true;
              CONSOLE_CBMEM = true;
              CONSOLE_SERIAL = debugSerial;
              INTEL_LPSS_UART_FOR_CONSOLE = debugSerial;
              DEFAULT_CONSOLE_LOGLEVEL_7 = debugSerial;
            }
            // lib.optionalAttrs (vbtBin != null) {
              INTEL_GMA_VBT_FILE = "${vbtBin}";
            }
            // extraConfig;

          postInstall = ''
            cp .config "$out/coreboot.config"
            cp build/fmap.fmd "$out/fmap.fmd"
            ${lib.optionalString (vpdBin != null) ''
              cbfstool "$out/coreboot.rom" write -r RO_VPD -f "${vpdBin}" -u -i 0xff
            ''}
          '';
        }).overrideAttrs (old: {
          buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
          makeFlags = (old.makeFlags or [ ]) ++ [
            "FUTILITY=${pkgs.vboot_reference}/bin/futility"
          ];
        })
      );

      mkQemuQ35 = lib.makeOverridable (
        {
          withUi ? false,
          extraConfig ? { },
        }:
        buildCoreboot {
          src = self;
          defconfig = "emulation_qemu_x86_q35_smm_tseg";
          patches = [ ];
          config =
            commonUefiConfig withUi
            // {
              # qemu-q35 does not link rom_media.c into romstage, so USE_UEFI_VARIABLE_STORE fails to link boot_device_rw.
              OPTION_BACKEND_NONE = true;
              DEFAULT_CONSOLE_LOGLEVEL_5 = true;
            }
            // extraConfig;
          # virtualisation.bios in NixOS VM tests expects bios.bin.
          postInstall = "cp $out/coreboot.rom $out/bios.bin";
        }
      );

      redrix = mkRedrix { };
      qemuQ35 = mkQemuQ35 { };
    in
    {
      lib.${system} = {
        inherit mkRedrix mkQemuQ35;
      };

      packages.${system} = {
        inherit redrix;
        qemu-q35 = qemuQ35;
        default = redrix;
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.cbfstool
          pkgs.flashrom
          pkgs.ifdtool
          pkgs.vboot_reference
        ];
      };

      checks.${system} = {
        qemu-q35-boot = import ./test-qemu-q35.nix {
          inherit pkgs;
          bios = qemuQ35;
        };

        redrix-verify =
          pkgs.runCommand "redrix-verify"
            {
              nativeBuildInputs = [
                pkgs.cbfstool
                pkgs.python3
                pkgs.vboot_reference
              ];
            }
            ''
              python3 ${./loom/verify-rom.py} ${redrix}
              touch "$out"
            '';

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
              cp ${./loom/weave.sh} "$TMPDIR/loom/weave.sh"
              cp ${./loom/test-weave.sh} "$TMPDIR/loom/test-weave.sh"
              cp ${./loom/loom.toml} "$TMPDIR/loom/loom.toml"
              cp ${./loom/verify-rom.py} "$TMPDIR/loom/verify-rom.py"
              chmod -R +w "$TMPDIR/loom"
              patchShebangs "$TMPDIR/loom"
              "$TMPDIR/loom/test-weave.sh"
              python3 -m py_compile "$TMPDIR/loom/verify-rom.py"
              touch "$out"
            '';
      };
    };
}
