{
  pkgs,
  sshHostKey ? null,
  sshAuthorizedKey ? null,
}:

let
  inherit (pkgs) lib;

  extraFiles =
    lib.optional (sshHostKey != null) "-files=${sshHostKey}:etc/ssh_host_key"
    ++ lib.optional (sshAuthorizedKey != null) "-files=${sshAuthorizedKey}:etc/authorized_keys";

  # Build a u-root busybox-style initramfs with patched newsshd (direct-tcpip
  # local port forwarding) and our LIO configfs `iscsi-target` command.
  initramfs = pkgs.stdenvNoCC.mkDerivation {
    pname = "u-root-linuxboot-iscsi-initramfs";
    version = pkgs.u-root.version;
    src = pkgs.u-root.src;

    patches = [ ./newsshd-direct-tcpip.patch ];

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

      mkdir -p cmds/exp/iscsi-target
      cp ${./iscsi-target/main.go} cmds/exp/iscsi-target/main.go

      u-root \
        -uinitcmd="" \
        ${lib.concatStringsSep " " extraFiles} \
        -o "$TMPDIR/initramfs.cpio" \
        ./cmds/core/init \
        ./cmds/core/gosh \
        ./cmds/core/cat \
        ./cmds/core/dd \
        ./cmds/core/dmesg \
        ./cmds/core/echo \
        ./cmds/core/grep \
        ./cmds/core/ip \
        ./cmds/core/ls \
        ./cmds/core/mkdir \
        ./cmds/core/mount \
        ./cmds/core/poweroff \
        ./cmds/core/sleep \
        ./cmds/core/sync \
        ./cmds/core/umount \
        ./cmds/core/uname \
        ./cmds/exp/newsshd \
        ./cmds/exp/iscsi-target

      xz --check=crc32 -9 -c "$TMPDIR/initramfs.cpio" > "$TMPDIR/initramfs.cpio.xz"

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm644 "$TMPDIR/initramfs.cpio.xz" "$out/initramfs.cpio.xz"
      runHook postInstall
    '';
  };

  kernelConfigFragment = pkgs.writeText "linuxboot-iscsi.config" ''
    CONFIG_64BIT=y
    CONFIG_SMP=y
    CONFIG_PRINTK=y
    CONFIG_EARLY_PRINTK=y
    CONFIG_TTY=y
    CONFIG_UNIX98_PTYS=y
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

    # Networking (virtio-net for QEMU VM test, igb for APU2)
    CONFIG_NET=y
    CONFIG_INET=y
    CONFIG_UNIX=y
    CONFIG_PACKET=y
    CONFIG_NETDEVICES=y
    CONFIG_ETHERNET=y
    CONFIG_VIRTIO_MENU=y
    CONFIG_VIRTIO=y
    CONFIG_VIRTIO_PCI=y
    CONFIG_VIRTIO_NET=y
    CONFIG_NET_VENDOR_INTEL=y
    CONFIG_IGB=y

    # LIO in-kernel iSCSI target over configfs
    CONFIG_SCSI=y
    CONFIG_TARGET_CORE=y
    CONFIG_TCM_IBLOCK=y
    CONFIG_ISCSI_TARGET=y
    CONFIG_CRYPTO=y
    CONFIG_CRYPTO_CRC32C=y
    CONFIG_LIBCRC32C=y
  '';

  kernel = pkgs.stdenv.mkDerivation {
    pname = "linuxboot-iscsi-kernel";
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
