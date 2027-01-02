{ pkgs }:

let
  inherit (pkgs) lib;

  # Build a u-root busybox-style initramfs containing core utilities and our
  # configfs USB Mass Storage `ums` command.
  initramfs = pkgs.stdenvNoCC.mkDerivation {
    pname = "u-root-linuxboot-ums-initramfs";
    version = pkgs.u-root.version;
    src = pkgs.u-root.src;

    nativeBuildInputs = [
      pkgs.u-root
      pkgs.go
      pkgs.xz
    ];

    buildPhase = ''
      runHook preBuild

      export HOME="$TMPDIR"
      export GOCACHE="$TMPDIR/gocache"
      export GOPATH="$TMPDIR/gopath"
      export CGO_ENABLED=0
      export GOFLAGS="-mod=vendor"

      mkdir -p cmds/exp/ums
      cp ${./ums/main.go} cmds/exp/ums/main.go

      u-root \
        -uinitcmd="" \
        -o "$TMPDIR/initramfs.cpio" \
        ./cmds/core/init \
        ./cmds/core/gosh \
        ./cmds/core/cat \
        ./cmds/core/dd \
        ./cmds/core/dmesg \
        ./cmds/core/echo \
        ./cmds/core/grep \
        ./cmds/core/hexdump \
        ./cmds/core/ls \
        ./cmds/core/mkdir \
        ./cmds/core/mount \
        ./cmds/core/poweroff \
        ./cmds/core/sleep \
        ./cmds/core/sync \
        ./cmds/core/umount \
        ./cmds/core/uname \
        ./cmds/exp/ums

      xz --check=crc32 -9 -c "$TMPDIR/initramfs.cpio" > "$TMPDIR/initramfs.cpio.xz"

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm644 "$TMPDIR/initramfs.cpio.xz" "$out/initramfs.cpio.xz"
      runHook postInstall
    '';
  };

  kernelConfigFragment = pkgs.writeText "linuxboot-ums.config" ''
    CONFIG_64BIT=y
    CONFIG_SMP=y
    CONFIG_PRINTK=y
    CONFIG_EARLY_PRINTK=y
    CONFIG_TTY=y
    CONFIG_SERIAL_8250=y
    CONFIG_SERIAL_8250_CONSOLE=y
    CONFIG_BINFMT_ELF=y
    CONFIG_BINFMT_SCRIPT=y
    CONFIG_BLK_DEV_INITRD=y
    CONFIG_RD_GZIP=y
    CONFIG_RD_XZ=y
    CONFIG_KERNEL_XZ=y

    CONFIG_PROC_FS=y
    CONFIG_SYSFS=y
    CONFIG_TMPFS=y
    CONFIG_DEVTMPFS=y
    CONFIG_DEVTMPFS_MOUNT=y
    CONFIG_CONFIGFS_FS=y

    CONFIG_PCI=y
    CONFIG_PCI_MSI=y
    CONFIG_ACPI=y
    CONFIG_BLOCK=y
    CONFIG_BLK_DEV=y
    CONFIG_PARTITION_ADVANCED=y
    CONFIG_MSDOS_PARTITION=y
    CONFIG_EFI_PARTITION=y

    # NVMe
    CONFIG_NVME_CORE=y
    CONFIG_BLK_DEV_NVME=y

    # USB core, gadget configfs mass_storage, dummy_hcd loopback, and usb-storage
    CONFIG_USB_SUPPORT=y
    CONFIG_USB=y
    CONFIG_USB_GADGET=y
    CONFIG_USB_LIBCOMPOSITE=y
    CONFIG_USB_F_MASS_STORAGE=y
    CONFIG_USB_CONFIGFS=y
    CONFIG_USB_CONFIGFS_MASS_STORAGE=y
    CONFIG_USB_DUMMY_HCD=y
    CONFIG_SCSI=y
    CONFIG_BLK_DEV_SD=y
    CONFIG_USB_STORAGE=y
  '';

  # Minimal LinuxBoot kernel built from nixpkgs' default Linux source.
  kernel = pkgs.stdenv.mkDerivation {
    pname = "linuxboot-ums-kernel";
    version = pkgs.linux.version;
    src = pkgs.linux.src;

    nativeBuildInputs = [
      pkgs.bc
      pkgs.bison
      pkgs.flex
      pkgs.perl
      pkgs.xz
      pkgs.pkg-config
      pkgs.openssl
      pkgs.elfutils
    ];

    enableParallelBuilding = true;
    dontStrip = true;
    dontPatchELF = true;

    configurePhase = ''
      runHook preConfigure
      patchShebangs scripts/
      make allnoconfig
      ./scripts/kconfig/merge_config.sh -m .config ${kernelConfigFragment}
      make olddefconfig
      runHook postConfigure
    '';

    buildPhase = ''
      runHook preBuild
      make -j"$NIX_BUILD_CORES" bzImage
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm644 arch/x86/boot/bzImage "$out/bzImage"
      install -Dm644 .config "$out/config"
      runHook postInstall
    '';
  };
in
{
  inherit initramfs kernel;
}
