{
  pkgs,
  bios,
  expectVboot ? false,
}:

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
  name = "qemu-q35-crabefi-tpm2-multi-bank";

  nodes.machine =
    { ... }:
    {
      virtualisation.useBootLoader = true;
      virtualisation.useEFIBoot = true;
      virtualisation.graphics = false;
      virtualisation.memorySize = 1024;
      boot.loader.systemd-boot.enable = true;
      boot.kernelParams = [ "console=ttyS0" ];

      # Boot coreboot (4-bank TPM_MEASURED_BOOT) + unmodified upstream CrabEFI.
      virtualisation.bios = bios;
      virtualisation.qemu.package = pkgs.lib.mkForce qemuNoPflash;
      virtualisation.qemu.options = [ "-machine q35" ];

      virtualisation.tpm.enable = true;
      virtualisation.tpm.deviceModel = "tpm-tis";

      environment.systemPackages = [ pkgs.python3 ];
    };

  testScript = ''
    machine.start()

    with subtest("coreboot starts upstream CrabEFI and chain-loads systemd-boot via UEFI"):
        machine.wait_for_console_text("CrabEFI Boot Menu")
        machine.send_key("1")
        machine.send_key("ret")

    with subtest("Reaches multi-user target via UEFI coreboot"):
        machine.wait_for_unit("multi-user.target")
        machine.succeed("test -e /boot/EFI/systemd/systemd-bootx64.efi")
        machine.succeed("test -d /sys/firmware/efi")
        machine.succeed("grep -q '^coreboot$' /sys/class/dmi/id/bios_vendor")
        machine.succeed("test -b /dev/vda")

    with subtest("Hardware TPM2 device and TCG2 event log are exposed"):
        machine.succeed("test -c /dev/tpm0")
        machine.succeed("test -r /sys/kernel/security/tpm0/binary_bios_measurements")

    with subtest("CrabEFI continues coreboot multi-bank TCG2 log in hardware TPM mode and extends all active PCR banks"):
        machine.succeed("""python3 - << 'PYEOF'
    import hashlib
    import pathlib
    import struct

    ALGS = {
        0x0004: ("sha1", 20, hashlib.sha1),
        0x000B: ("sha256", 32, hashlib.sha256),
        0x000C: ("sha384", 48, hashlib.sha384),
        0x000D: ("sha512", 64, hashlib.sha512),
    }

    log = pathlib.Path("/sys/kernel/security/tpm0/binary_bios_measurements").read_bytes()
    assert len(log) > 64, f"event log too short: {len(log)}"

    # Parse Spec ID Event03 header (TCG_PCR_EVENT).
    pcr_idx, ev_type = struct.unpack_from("<II", log, 0)
    ev_size = struct.unpack_from("<I", log, 28)[0]
    assert pcr_idx == 0 and ev_type == 3, f"unexpected SpecID header: pcr={pcr_idx} type={ev_type}"
    off = 32
    sig = log[off : off + 16]
    assert sig == b"Spec ID Event03" + bytes([0]), f"unexpected SpecID signature: {sig!r}"
    num_algs = struct.unpack_from("<I", log, off + 24)[0]
    assert num_algs == 4, f"expected 4 algorithms in SpecID, got {num_algs}"

    alg_off = off + 28
    spec_algs = []
    for _ in range(num_algs):
        alg_id, digest_size = struct.unpack_from("<HH", log, alg_off)
        assert alg_id in ALGS and ALGS[alg_id][1] == digest_size, f"bad alg {alg_id:#x}/{digest_size}"
        spec_algs.append(alg_id)
        alg_off += 4
    assert set(spec_algs) == set(ALGS.keys()), f"SpecID alg mismatch: {spec_algs}"

    # Advance past SpecID event to packed TCG_PCR_EVENT2 entries.
    pos = 32 + ev_size
    replayed = {alg: {pcr: bytes(ALGS[alg][1]) for pcr in range(24)} for alg in ALGS}
    saw_coreboot_event = False
    saw_vboot_event = False
    saw_uefi_event = False
    event_count = 0

    while pos + 12 <= len(log):
        pcr, etype, dcount = struct.unpack_from("<III", log, pos)
        if pcr == 0 and etype == 0 and dcount == 0:
            break
        pos += 12
        assert dcount == 4, f"event {event_count} has digest_count={dcount}, expected 4"
        seen_algs = set()
        for _ in range(dcount):
            alg_id = struct.unpack_from("<H", log, pos)[0]
            pos += 2
            assert alg_id in ALGS, f"unknown alg {alg_id:#x} in event {event_count}"
            _, dlen, hfn = ALGS[alg_id]
            digest = log[pos : pos + dlen]
            pos += dlen
            seen_algs.add(alg_id)
            if pcr < 24 and etype != 3:
                replayed[alg_id][pcr] = hfn(replayed[alg_id][pcr] + digest).digest()
        assert seen_algs == set(ALGS.keys()), f"event {event_count} missing banks: {seen_algs}"
        dlen = struct.unpack_from("<I", log, pos)[0]
        pos += 4
        data = log[pos : pos + dlen]
        pos += dlen
        if data.startswith((b"FMAP:", b"CBFS:")):
            saw_coreboot_event = True
        if data.startswith(b"VBOOT:"):
            saw_vboot_event = True
        if etype in (0x80000001, 0x80000003, 0x80000004, 0x00000004):
            saw_uefi_event = True
        event_count += 1

    assert saw_coreboot_event, "no coreboot measurements found in TCG2 event log"
    assert saw_uefi_event, "no CrabEFI UEFI measurements found in TCG2 event log"
    expect_vboot = ${if expectVboot then "True" else "False"}
    if expect_vboot:
        assert saw_vboot_event, "no VBOOT measurements found in TCG2 event log"

    # Verify hardware TPM PCRs across all 4 banks are non-zero and match replayed event log.
    # (PCR 10 is also extended by Linux IMA after boot, so vboot is verified via PCR 1 + event log.)
    pcrs_to_check = (1, 2, 4, 7) if expect_vboot else (2, 4, 7)
    for alg_id, (name, dlen, _) in ALGS.items():
        zero_hex = "00" * dlen
        for pcr in pcrs_to_check:
            pcr_path = pathlib.Path(f"/sys/class/tpm/tpm0/pcr-{name}/{pcr}")
            actual = pcr_path.read_text().strip().lower()
            expected = replayed[alg_id][pcr].hex()
            assert actual != zero_hex, f"PCR {pcr} ({name}) is still zero (CrabEFI fell back to log-only mode?)"
            assert actual == expected, f"PCR {pcr} ({name}) mismatch: hw={actual} != replayed={expected}"

    print(f"Verified {event_count} 4-bank TCG2 events and exact PCR {pcrs_to_check} replay across SHA-1/256/384/512.")
    PYEOF""")
  '';
}
