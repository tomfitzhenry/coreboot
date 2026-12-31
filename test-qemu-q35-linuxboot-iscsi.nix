# Two-node NixOS VM test for coreboot vboot + LinuxBoot (kernel + u-root)
# exposing an NVMe drive as an in-kernel LIO iSCSI target bound to loopback
# only (127.0.0.1:3260), accessed from a separate NixOS client VM over an
# SSH local port forward (`ssh -L 3260:127.0.0.1:3260`) via patched u-root
# `newsshd` (direct-tcpip).
{
  pkgs,
  mkTargetRom,
}:
let
  sshKeys = pkgs.runCommand "linuxboot-iscsi-test-ssh-keys" {
    nativeBuildInputs = [ pkgs.openssh ];
  } ''
    mkdir -p "$out"
    ssh-keygen -t rsa -b 2048 -m PEM -N "" -f "$out/host_key"
    ssh-keygen -t ed25519 -N "" -f "$out/client_key"
  '';

  targetRom = mkTargetRom {
    sshHostKey = "${sshKeys}/host_key";
    sshAuthorizedKey = "${sshKeys}/client_key.pub";
  };
in
{
  name = "coreboot-q35-linuxboot-iscsi-ssh";

  meta = with pkgs.lib.maintainers; {
    maintainers = [ tomfitzhenry ];
  };

  nodes.target =
    { lib, ... }:
    {
      virtualisation.useBootLoader = true;
      virtualisation.vlans = [ 1 ];
      virtualisation.memorySize = 512;
      virtualisation.qemu.drives = lib.mkForce [ ];
      virtualisation.sharedDirectories = lib.mkForce { };
      virtualisation.qemu.forceAccel = lib.mkForce true;

      virtualisation.qemu.options = [
        "-bios ${targetRom}/coreboot.rom"
        "-machine q35"
        "-drive file=/tmp/nvme.img,format=raw,if=none,id=nvme0"
        "-device nvme,drive=nvme0,serial=LBISCSI1"
      ];
    };

  nodes.client =
    { ... }:
    {
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "192.168.1.1";
          prefixLength = 24;
        }
      ];
      networking.firewall.enable = false;

      services.openiscsi = {
        enable = true;
        name = "iqn.2026-12.org.linuxboot:client";
      };

      environment.systemPackages = [
        pkgs.openssh
        pkgs.netcat
      ];
    };

  testScript = ''
    nvme_path = "/tmp/nvme.img"
    initial_marker = b"LINUXBOOT-NVME-ISCSI-INITIAL-MARKER\n"
    written_marker = b"WRITTEN-OVER-ISCSI-VIA-SSH\n"

    # Create a 16 MiB raw NVMe image with a known marker in sector 0.
    with open(nvme_path, "wb") as f:
      f.truncate(16 * 1024 * 1024)
      f.seek(0)
      f.write(initial_marker)

    target.start()
    client.start()

    with subtest("coreboot vboot boots LinuxBoot and u-root on target"):
      target.wait_for_console_text("Slot A is selected")
      target.wait_for_console_text("Welcome to u-root!")
      target.wait_for_console_text("Setting console log level")

    with subtest("Configure networking, LIO iSCSI target (loopback), and patched newsshd"):
      target.send_console("ip link set lo up && echo LO'_'OK\n")
      target.wait_for_console_text("LO_OK")

      # In runNixOSTest, eth1 is vlan1 when eth0 is SLIRP; fall back to eth0 if only one NIC exists.
      target.send_console("ip link set eth1 up && ip addr add 192.168.1.2/24 dev eth1 && ip addr show && echo NET'_'OK\n")
      target.wait_for_console_text("NET_OK")

      target.send_console("iscsi-target -detach /dev/nvme0n1\n")
      target.wait_for_console_text("iscsi-target: exposing /dev/nvme0n1 as iqn.2026-12.org.linuxboot:target0 on 127.0.0.1:3260")

      target.send_console("newsshd -h /etc/ssh_host_key -k /etc/authorized_keys -p 22 &\n")
      target.wait_for_console_text("starting ssh server on port 22")

    with subtest("Client verifies iSCSI is not exposed on LAN and tunnels via SSH -L"):
      client.wait_for_unit("network-addresses-eth1.service")
      client.wait_for_unit("iscsid.service")
      client.succeed("install -m 600 ${sshKeys}/client_key /root/client_key")

      # Direct connection to target's LAN IP port 3260 must fail (loopback-only portal).
      client.fail("nc -z -w 2 192.168.1.2 3260")

      # Open local port forward through u-root newsshd (direct-tcpip).
      client.succeed(
        "ssh -fN -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        "-i /root/client_key -L 3260:127.0.0.1:3260 root@192.168.1.2"
      )
      client.wait_for_open_port(3260)

    with subtest("Client discovers, logs into iSCSI over SSH, reads and writes NVMe"):
      client.succeed("iscsiadm -m discovery -t sendtargets -p 127.0.0.1:3260")
      client.succeed("iscsiadm -m node --login -p 127.0.0.1:3260")
      client.wait_until_succeeds("test -b /dev/sda", timeout=30)

      # Read pre-populated NVMe sector 0 through iSCSI.
      client.succeed(
        "dd if=/dev/sda bs=512 count=1 status=none | grep -q 'LINUXBOOT-NVME-ISCSI-INITIAL-MARKER'"
      )

      # Write marker to sector 1 through iSCSI and flush.
      client.succeed(
        "printf 'WRITTEN-OVER-ISCSI-VIA-SSH\\n' | dd of=/dev/sda bs=512 seek=1 conv=sync status=none && sync"
      )
      client.succeed("iscsiadm -m node --logout -p 127.0.0.1:3260")

    with subtest("Power off target and verify persistence in backing NVMe image"):
      target.send_console("sync && poweroff\n")
      target.wait_for_shutdown()

      with open(nvme_path, "rb") as f:
        f.seek(512)
        sector1 = f.read(512)
      assert written_marker in sector1, f"Expected {written_marker!r} in sector 1, got {sector1[:64]!r}"
  '';
}
