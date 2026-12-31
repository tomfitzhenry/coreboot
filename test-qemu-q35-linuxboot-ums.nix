# Test coreboot + LinuxBoot (Linux kernel + u-root) exposing an NVMe drive over
# USB Mass Storage via configfs (`ums`), analogous to U-Boot's `ums` command.
#
# The kernel includes `dummy_hcd` (loopback UDC + HCD) and `usb-storage`, so
# binding the configfs mass_storage gadget to `dummy_udc.0` causes the host
# side of the loopback controller to enumerate the gadget and attach it as
# `/dev/sda`. The test verifies:
#   1. coreboot boots the LinuxBoot kernel and u-root initramfs on QEMU q35.
#   2. `ums -detach /dev/nvme0n1` configures configfs and binds `dummy_udc.0`.
#   3. The USB host stack enumerates the "LinuxBoot UMS" gadget as `/dev/sda`.
#   4. Data pre-written to the NVMe image is readable through `/dev/sda`.
#   5. Data written through `/dev/sda` lands on `/dev/nvme0n1` and persists in
#      the backing NVMe image after `ums -stop` and `poweroff`.
{
  pkgs,
  rom,
}:
{
  name = "coreboot-q35-linuxboot-ums";

  meta = with pkgs.lib.maintainers; {
    maintainers = [ tomfitzhenry ];
  };

  nodes.machine =
    { lib, ... }:
    {
      # We boot coreboot + LinuxBoot directly instead of NixOS, so disable the
      # default NixOS root disk and virtiofs shares.
      virtualisation.qemu.drives = lib.mkForce [ ];
      virtualisation.sharedDirectories = lib.mkForce { };
      virtualisation.qemu.forceAccel = lib.mkForce true;

      virtualisation.qemu.options = lib.mkForce [
        "-bios ${rom}/coreboot.rom"
        "-machine q35,accel=kvm"
        "-cpu max"
        "-m 512"
        "-drive file=/tmp/nvme.img,format=raw,if=none,id=nvme0"
        "-device nvme,drive=nvme0,serial=LBUMS001"
      ];
    };

  testScript = ''
    nvme_path = "/tmp/nvme.img"
    initial_marker = b"LINUXBOOT-NVME-UMS-INITIAL-MARKER\n"
    written_marker = b"WRITTEN-OVER-USB-MASS-STORAGE\n"

    # Create a 16 MiB raw NVMe image with a known marker in sector 0.
    with open(nvme_path, "wb") as f:
      f.truncate(16 * 1024 * 1024)
      f.seek(0)
      f.write(initial_marker)

    machine.start()

    with subtest("coreboot vboot boots LinuxBoot and u-root"):
      machine.wait_for_console_text("Slot A is selected")
      machine.wait_for_console_text("Welcome to u-root!")
      machine.wait_for_console_text("Setting console log level")

    with subtest("NVMe device and dummy_udc.0 are present"):
      machine.send_console("ls -l /dev/nvme0n1 /sys/class/udc/dummy_udc.0 && echo CHECK_DEVS'_'OK\n")
      machine.wait_for_console_text("CHECK_DEVS_OK")

    with subtest("Expose /dev/nvme0n1 via configfs UMS"):
      machine.send_console("ums -detach /dev/nvme0n1\n")
      machine.wait_for_console_text("ums: exposing /dev/nvme0n1 via UDC dummy_udc.0")
      machine.send_console("while [ ! -b /dev/sda ]; do sleep 1; done && echo USB_SDA'_'OK\n")
      machine.wait_for_console_text("USB_SDA_OK")

    with subtest("USB host sees LinuxBoot UMS descriptors"):
      machine.send_console("grep 'LinuxBoot UMS' /sys/bus/usb/devices/*/product && echo USB_DESC'_'OK\n")
      machine.wait_for_console_text("USB_DESC_OK")

    with subtest("Read pre-populated NVMe data through USB Mass Storage (/dev/sda)"):
      machine.send_console("dd if=/dev/sda bs=512 count=1 2>/dev/null | grep -q 'LINUXBOOT-NVME-UMS-INITIAL-MARKER' && echo USB_READ'_'OK\n")
      machine.wait_for_console_text("USB_READ_OK")

    with subtest("Write data through /dev/sda and verify it lands on /dev/nvme0n1"):
      machine.send_console("echo 'WRITTEN-OVER-USB-MASS-STORAGE' | dd of=/dev/sda bs=512 seek=1 && sync && echo USB_WRITE'_'OK\n")
      machine.wait_for_console_text("USB_WRITE_OK")

      machine.send_console("ums -stop\n")
      machine.wait_for_console_text("ums: stopped gadget linuxboot_ums")

      machine.send_console("dd if=/dev/nvme0n1 bs=512 skip=1 count=1 2>/dev/null | grep -q 'WRITTEN-OVER-USB-MASS-STORAGE' && echo NVME_VERIFY'_'OK\n")
      machine.wait_for_console_text("NVME_VERIFY_OK")

    with subtest("Power off and verify persistence in backing NVMe image"):
      machine.send_console("poweroff\n")
      machine.wait_for_shutdown()

      with open(nvme_path, "rb") as f:
        f.seek(512)
        sector1 = f.read(512)
      assert written_marker in sector1, f"Expected {written_marker!r} in sector 1, got {sector1[:64]!r}"
  '';
}
