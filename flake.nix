{
  description = "Coreboot 26.12 + CrabEFI UEFI firmware for redrix, APU2/APU3, CWWK ADLN-NAS, and QEMU Q35";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    crane.url = "github:ipetkov/crane";
    coreboot-blobs = {
      url = "github:coreboot/blobs/c236894e3c1de8501f007a9bf61255684c89cd30";
      flake = false;
    };
    # LPSS I2C touchpad + TPM2 measured boot fixes; switch to ArthurHeymans/CrabEFI once merged.
    crabefi-src = {
      url = "github:tomfitzhenry/CrabEFI/feat/intel-lpss-i2c";
      flake = false;
    };
    # Unmodified upstream CrabEFI (includes commit 58adaa42 tightening hardware_log_selection).
    crabefi-upstream-src = {
      url = "github:ArthurHeymans/CrabEFI/afd21d725d52eba9be312d4f1aea260d98891b3d";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
      crane,
      coreboot-blobs,
      crabefi-src,
      crabefi-upstream-src,
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ (import rust-overlay) ];
        # Allow only redistributable Intel firmware blobs required by Alder Lake / Twin Lake.
        config.allowUnfreePredicate =
          pkg:
          builtins.elem (pkg.pname or "") [
            "intel-fsp"
            "microcode-intel"
          ];
      };
      inherit (pkgs) lib;

      buildCoreboot = pkgs.callPackage ./nix/build-coreboot.nix { };
      linuxbootUms = import ./nix/linuxboot-ums { inherit pkgs; };
      mkLinuxbootIscsi =
        {
          sshHostKey ? null,
          sshAuthorizedKey ? null,
        }:
        import ./nix/linuxboot-iscsi {
          inherit pkgs sshHostKey sshAuthorizedKey;
        };
      mkCrabefi =
        {
          src ? crabefi-src,
          withUi ? false,
          extraFeatures ? [ ],
        }:
        import ./nix/crabefi.nix {
          inherit
            pkgs
            crane
            withUi
            extraFeatures
            ;
          crabefi-src = src;
        };
      crabefiHeadless = mkCrabefi { };
      crabefiUi = mkCrabefi { withUi = true; };
      crabefiUpstream = mkCrabefi { src = crabefi-upstream-src; };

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

      crabefiWithLpss = withUi: if withUi then crabefiUi.package else crabefiHeadless.package;

      # Shared CrabEFI + CFR config exercised on both redrix and QEMU Q35.
      commonUefiConfig = withUi: {
        PAYLOAD_ELF = true;
        PAYLOAD_IS_UEFI = true;
        PAYLOAD_FILE = (crabefiWithLpss withUi).payload;
        DRIVERS_OPTION_CFR = true;
      };

      # Headless CrabEFI ELF payload config for APU2, APU3, and CWWK ADLN-NAS.
      headlessCrabefiConfig = {
        PAYLOAD_NONE = false;
        PAYLOAD_SEABIOS = false;
        PXE = false;
        BUILD_IPXE = false;
        MEMTEST_SECONDARY_PAYLOAD = false;
        PAYLOAD_ELF = true;
        PAYLOAD_FILE = crabefiHeadless.package.payload;
        COMPRESSED_PAYLOAD_LZMA = true;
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
              VBOOT_CLEAR_RECOVERY_IN_RAMSTAGE = true;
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
            "UPDATED_SUBMODULES=1"
            "FUTILITY=${pkgs.vboot_reference}/bin/futility"
          ];
        })
      );

      mkApuVboot =
        {
          name,
          defconfig,
          extraConfig ? { },
        }:
        (buildCoreboot {
          src = self;
          inherit defconfig;
          pname = "coreboot-${name}-vboot";
          patches = [ ];
          files = {
            "3rdparty/blobs" = coreboot-blobs;
          };
          config =
            headlessCrabefiConfig
            // {
              USE_BLOBS = true;
              VBOOT = true;
              VBOOT_SLOTS_RW_AB = true;
            }
            // extraConfig;
          postInstall = ''
            cp .config "$out/coreboot.config"
            cp build/fmap.fmd "$out/fmap.fmd"
          '';
        }).overrideAttrs (old: {
          buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
          makeFlags = (old.makeFlags or [ ]) ++ [
            "UPDATED_SUBMODULES=1"
            "FUTILITY=${pkgs.vboot_reference}/bin/futility"
          ];
        });

      mkCwwkAdlnNasVboot = lib.makeOverridable (
        {
          extraConfig ? { },
        }:
        (buildCoreboot {
          src = self;
          defconfig = null;
          defconfigFile = null;
          pname = "coreboot-cwwk-adln-nas-vboot";
          patches = [ ];
          files = {
            "3rdparty/blobs" = coreboot-blobs;
            "3rdparty/fsp" = intelFsp;
            "3rdparty/intel-microcode" = microcodeIntelRaw;
          };
          config =
            headlessCrabefiConfig
            // {
              VENDOR_CWWK = true;
              BOARD_CWWK_CW_ADLN_NAS_TWINLAKE = true;
              CPU_MICROCODE_CBFS_DEFAULT_BINS = true;
              SMMSTORE = true;
              USE_BLOBS = true;
              VBOOT = true;
              VBOOT_SLOTS_RW_AB = true;
            }
            // extraConfig;
          postInstall = ''
            cp .config "$out/coreboot.config"
            cp build/fmap.fmd "$out/fmap.fmd"
          '';
        }).overrideAttrs (old: {
          buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
          makeFlags = (old.makeFlags or [ ]) ++ [
            "UPDATED_SUBMODULES=1"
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
      apu2-vboot = mkApuVboot {
        name = "pcengines-apu2";
        defconfig = "pcengines_apu2";
      };
      apu3-vboot = mkApuVboot {
        name = "pcengines-apu3";
        defconfig = "pcengines_apu3";
      };
      cwwk-adln-nas-vboot = mkCwwkAdlnNasVboot { };
      qemuQ35 = mkQemuQ35 { };
      qemuQ35Tpm2 = mkQemuQ35 {
        extraConfig = {
          PAYLOAD_FILE = crabefiUpstream.package.payload;
          TPM2 = true;
          TPM_MEASURED_BOOT = true;
          TPM_LOG_TPM2 = true;
          TPM_HASH_SHA256 = true;
          DEFAULT_CONSOLE_LOGLEVEL_7 = true;
        };
      };
      qemuQ35VbootTpm2 =
        (mkQemuQ35 {
          extraConfig = {
            PAYLOAD_FILE = crabefiUpstream.package.payload;
            VBOOT = true;
            VBOOT_SLOTS_RW_AB = true;
            # qemu-q35's vboot-rwab-8M.fmd has no SMMSTORE region.
            SMMSTORE = false;
            TPM2 = true;
            TPM_MEASURED_BOOT = true;
            TPM_LOG_TPM2 = true;
            TPM_HASH_SHA256 = true;
            DEFAULT_CONSOLE_LOGLEVEL_7 = true;
          };
        }).overrideAttrs
          (old: {
            buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
            makeFlags = (old.makeFlags or [ ]) ++ [
              "UPDATED_SUBMODULES=1"
              "FUTILITY=${pkgs.vboot_reference}/bin/futility"
            ];
          });

      qemuQ35LinuxbootUms =
        (buildCoreboot {
          src = self;
          defconfig = "emulation_qemu_x86_q35_smm_tseg";
          pname = "coreboot-qemu-q35-vboot-linuxboot-ums";
          patches = [ ];
          config = {
            PAYLOAD_NONE = false;
            PAYLOAD_SEABIOS = false;
            PXE = false;
            BUILD_IPXE = false;
            MEMTEST_SECONDARY_PAYLOAD = false;
            PAYLOAD_LINUX = true;
            PAYLOAD_FILE = "${linuxbootUms.kernel}/bzImage";
            LINUX_INITRD = "${linuxbootUms.initramfs}/initramfs.cpio.xz";
            LINUX_COMMAND_LINE = "console=ttyS0,115200 earlyprintk=serial,ttyS0,115200";
            COMPRESSED_PAYLOAD_NONE = true;
            COREBOOT_ROMSIZE_KB_16384 = true;
            FMDFILE = "${./q35-linuxboot-vboot.fmd}";
            VBOOT = true;
            VBOOT_SLOTS_RW_AB = true;
            VBOOT_MOCK_SECDATA = true;
            VBOOT_ALWAYS_ALLOW_UDC = true;
            SMMSTORE = false;
            DEFAULT_CONSOLE_LOGLEVEL_8 = true;
          };
        }).overrideAttrs
          (old: {
            buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
            makeFlags = (old.makeFlags or [ ]) ++ [
              "UPDATED_SUBMODULES=1"
              "FUTILITY=${pkgs.vboot_reference}/bin/futility"
            ];
          });

      qemuQ35LinuxbootIscsi = mkQemuQ35LinuxbootIscsi { };

      mkQemuQ35LinuxbootIscsi =
        {
          sshHostKey ? null,
          sshAuthorizedKey ? null,
        }:
        let
          lb = mkLinuxbootIscsi { inherit sshHostKey sshAuthorizedKey; };
        in
        (buildCoreboot {
          src = self;
          defconfig = "emulation_qemu_x86_q35_smm_tseg";
          pname = "coreboot-qemu-q35-vboot-linuxboot-iscsi";
          patches = [ ];
          config = {
            PAYLOAD_NONE = false;
            PAYLOAD_SEABIOS = false;
            PXE = false;
            BUILD_IPXE = false;
            MEMTEST_SECONDARY_PAYLOAD = false;
            PAYLOAD_LINUX = true;
            PAYLOAD_FILE = "${lb.kernel}/bzImage";
            LINUX_INITRD = "${lb.initramfs}/initramfs.cpio.xz";
            LINUX_COMMAND_LINE = "console=ttyS0,115200 earlyprintk=serial,ttyS0,115200";
            COMPRESSED_PAYLOAD_NONE = true;
            COREBOOT_ROMSIZE_KB_16384 = true;
            FMDFILE = "${./q35-linuxboot-iscsi-vboot.fmd}";
            VBOOT = true;
            VBOOT_SLOTS_RW_A = true;
            VBOOT_MOCK_SECDATA = true;
            SMMSTORE = false;
            DEFAULT_CONSOLE_LOGLEVEL_8 = true;
          };
        }).overrideAttrs
          (old: {
            buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.openssl ];
            makeFlags = (old.makeFlags or [ ]) ++ [
              "UPDATED_SUBMODULES=1"
              "FUTILITY=${pkgs.vboot_reference}/bin/futility"
            ];
          });

      release = pkgs.runCommand "coreboot-crabefi-release-${self.shortRev or self.dirtyShortRev or "unknown"}" { } ''
        mkdir -p "$out"
        install -m644 ${apu2-vboot}/coreboot.rom "$out/coreboot-pcengines-apu2-vboot.rom"
        install -m644 ${apu2-vboot}/coreboot.config "$out/coreboot-pcengines-apu2-vboot.config"
        install -m644 ${apu2-vboot}/fmap.fmd "$out/coreboot-pcengines-apu2-vboot.fmap.fmd"

        install -m644 ${apu3-vboot}/coreboot.rom "$out/coreboot-pcengines-apu3-vboot.rom"
        install -m644 ${apu3-vboot}/coreboot.config "$out/coreboot-pcengines-apu3-vboot.config"
        install -m644 ${apu3-vboot}/fmap.fmd "$out/coreboot-pcengines-apu3-vboot.fmap.fmd"

        install -m644 ${cwwk-adln-nas-vboot}/coreboot.rom "$out/coreboot-cwwk-adln-nas-vboot.rom"
        install -m644 ${cwwk-adln-nas-vboot}/coreboot.config "$out/coreboot-cwwk-adln-nas-vboot.config"
        install -m644 ${cwwk-adln-nas-vboot}/fmap.fmd "$out/coreboot-cwwk-adln-nas-vboot.fmap.fmd"

        install -m644 ${redrix}/coreboot.rom "$out/coreboot-google-redrix-vboot.rom"
        install -m644 ${redrix}/coreboot.config "$out/coreboot-google-redrix-vboot.config"
        install -m644 ${redrix}/fmap.fmd "$out/coreboot-google-redrix-vboot.fmap.fmd"

        (cd "$out" && sha256sum *.rom *.config *.fmap.fmd > SHA256SUMS)
      '';

      mkVerifyCheck =
        board: romPkg:
        pkgs.runCommand "${board}-verify"
          {
            nativeBuildInputs = [
              pkgs.cbfstool
              pkgs.python3
              pkgs.vboot_reference
            ];
          }
          ''
            python3 ${./ci/verify-rom.py} --board ${board} ${romPkg}
            touch "$out"
          '';
    in
    {
      lib.${system} = {
        inherit mkRedrix mkQemuQ35;
      };

      packages.${system} = {
        inherit
          redrix
          apu2-vboot
          apu3-vboot
          cwwk-adln-nas-vboot
          release
          ;
        qemu-q35 = qemuQ35;
        qemu-q35-tpm2 = qemuQ35Tpm2;
        qemu-q35-vboot-tpm2 = qemuQ35VbootTpm2;
        qemu-q35-linuxboot-ums = qemuQ35LinuxbootUms;
        qemu-q35-linuxboot-iscsi = qemuQ35LinuxbootIscsi;
        crabefi = crabefiHeadless.package;
        crabefi-tests = crabefiHeadless.tests;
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
          bios = qemuQ35VbootTpm2;
          expectVboot = true;
        };

        qemu-q35-linuxboot-ums = pkgs.testers.runNixOSTest (
          import ./test-qemu-q35-linuxboot-ums.nix {
            inherit pkgs;
            rom = qemuQ35LinuxbootUms;
          }
        );

        qemu-q35-linuxboot-iscsi = pkgs.testers.runNixOSTest (
          import ./test-qemu-q35-linuxboot-iscsi.nix {
            inherit pkgs;
            mkTargetRom = mkQemuQ35LinuxbootIscsi;
          }
        );

        crabefi-tests = crabefiHeadless.tests;

        redrix-verify = mkVerifyCheck "redrix" redrix;
        apu2-verify = mkVerifyCheck "apu2" apu2-vboot;
        apu3-verify = mkVerifyCheck "apu3" apu3-vboot;
        cwwk-verify = mkVerifyCheck "cwwk" cwwk-adln-nas-vboot;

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
              cp ${./ci/integrate.py} "$TMPDIR/ci/integrate.py"
              cp ${./ci/test-integrate.sh} "$TMPDIR/ci/test-integrate.sh"
              cp ${./ci/integrate.toml} "$TMPDIR/ci/integrate.toml"
              cp ${./ci/verify-rom.py} "$TMPDIR/ci/verify-rom.py"
              chmod -R +w "$TMPDIR/ci"
              patchShebangs "$TMPDIR/ci"
              mypy --strict --cache-dir="$TMPDIR/mypy-cache" "$TMPDIR/ci/integrate.py"
              ruff check --cache-dir="$TMPDIR/ruff-cache" "$TMPDIR/ci/integrate.py"
              "$TMPDIR/ci/test-integrate.sh"
              python3 -m py_compile "$TMPDIR/ci/verify-rom.py"
              touch "$out"
            '';
      };
    };
}
