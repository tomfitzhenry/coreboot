{ pkgs, bios }:

let
  # Work around upstream nixpkgs qemu-vm.nix passing OVMF pflash + cfi.pflash01
  # flags alongside -bios when useEFIBoot = true, which causes QEMU to ignore -bios.
  qemuNoPflash = pkgs.symlinkJoin {
    name = "qemu-no-pflash";
    paths = [ pkgs.qemu_kvm ];
    postBuild = ''
      rm "$out/bin/qemu-system-x86_64"
      cat > "$out/bin/qemu-system-x86_64" << 'EOF'
      #!${pkgs.runtimeShell}
      args=()
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -drive)
            case "''${2:-}" in
              if=pflash,*) shift 2; continue ;;
            esac
            ;;
          -global)
            case "''${2:-}" in
              driver=cfi.pflash01,*) shift 2; continue ;;
            esac
            ;;
        esac
        args+=("$1")
        shift
      done
      exec ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 "''${args[@]}"
      EOF
      chmod +x "$out/bin/qemu-system-x86_64"
    '';
  };
in
pkgs.testers.runNixOSTest {
  name = "redrix-qemu-q35-crabefi";

  nodes.machine =
    { ... }:
    {
      virtualisation.useBootLoader = true;
      virtualisation.useEFIBoot = true;
      boot.loader.systemd-boot.enable = true;
      boot.kernelParams = [ "console=ttyS0" ];

      # Boot coreboot + CrabEFI firmware instead of OVMF.
      virtualisation.bios = bios;
      virtualisation.qemu.package = pkgs.lib.mkForce qemuNoPflash;
      virtualisation.qemu.options = [ "-machine q35" ];
    };

  testScript = ''
    machine.start()

    with subtest("coreboot starts CrabEFI and chain-loads systemd-boot via UEFI"):
        machine.wait_for_console_text("CrabEFI Boot Menu")
        machine.send_key("1")
        machine.send_key("ret")

    with subtest("systemd-boot is installed on the ESP"):
        machine.succeed("test -e /boot/EFI/systemd/systemd-bootx64.efi")

    with subtest("Boots via UEFI using coreboot + CrabEFI from virtio"):
        machine.succeed("test -d /sys/firmware/efi")
        machine.succeed("grep -q '^coreboot$' /sys/class/dmi/id/bios_vendor")
        machine.succeed("test -b /dev/vda")

    with subtest("Reaches multi-user target"):
        machine.wait_for_unit("multi-user.target")
  '';
}
