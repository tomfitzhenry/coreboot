#!/usr/bin/env python3
"""Validate a built coreboot ROM, config, and FMAP for privacy and layout invariants."""

import argparse
import re
import subprocess
import sys
from pathlib import Path

REDRIX_ROM_SIZE = 32 * 1024 * 1024  # 32 MiB
APU_ROM_SIZE = 8 * 1024 * 1024  # 8 MiB
CWWK_ROM_SIZE = 16 * 1024 * 1024  # 16 MiB
CWWK_RESERVED_IFD_ME_SIZE = 0x600000

EXPECTED_FMAP_OFFSET = 0x1804000
EXPECTED_RW_SECTION_B_OFFSET = 0x1000000
MIN_SMMSTORE_SIZE = 0x80000
SMMSTORE_ALIGN = 0x10000  # 64 KiB

# Standard vboot_reference tests/devkeys/root_key.vbpubk SHA-1 digest.
VBOOT_DEVKEY_ROOT_SHA1 = "b11d74edd286c144e1135b49e7f0bc20cf041f10"

EXPECTED_EMPTY_REGIONS = {
    "SI_DESC": (0x0, 0x1000),
    "SI_ME": (0x1000, 0x4FF000),
    "RO_VPD": (0x1800000, 0x4000),
    "SMMSTORE": (0xF40000, 0x80000),
}

REQUIRED_DEVKEY_CONFIGS = (
    "CONFIG_VBOOT_ROOT_KEY",
    "CONFIG_VBOOT_FIRMWARE_PRIVKEY",
    "CONFIG_VBOOT_KEYBLOCK",
    "CONFIG_VBOOT_RECOVERY_KEY",
    "CONFIG_VBOOT_KERNEL_KEY",
)

HOME_DEV_PATTERN = ("hardcoded /home/dev path", re.compile(rb"/home/dev"))

REDRIX_FORBIDDEN_ROM_PATTERNS = (
    HOME_DEV_PATTERN,
    # Upstream redrix devicetree embeds null-terminated MAX98390 VPD key names
    # (dsm_calib_r0_0\0); reject key=value calibration assignments instead.
    ("dsm_calib_ calibration value", re.compile(rb"dsm_calib_[A-Za-z0-9_]+=")),
)


def run(cmd):
    res = subprocess.run(cmd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if res.returncode != 0:
        raise RuntimeError(
            f"command failed ({res.returncode}): {' '.join(cmd)}\n"
            f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res.stdout


def parse_cbfstool_layout(output):
    sections = {}
    rx = re.compile(r"^'([^']+)'\s+\(([^)]+)\)\s*$")
    for line in output.splitlines():
        m = rx.match(line.strip())
        if not m:
            continue
        name, meta = m.group(1), m.group(2)
        size_m = re.search(r"size\s+(\d+)", meta)
        off_m = re.search(r"offset\s+(\d+)", meta)
        if size_m and off_m:
            sections[name] = (int(off_m.group(1)), int(size_m.group(1)))
    return sections


def parse_fmd_region_names(fmd_text):
    names = set()
    for line in fmd_text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line or line == "}":
            continue
        m = re.match(r"^([A-Za-z0-9_]+)(?:\([^)]*\))?(?:@[0-9A-Za-z_]+)?(?:\s+[0-9A-Za-z_]+)?\s*\{?$", line)
        if m and m.group(1) != "FLASH":
            names.add(m.group(1))
    return names


def parse_kconfig(config_text):
    values = {}
    unset = set()
    for raw in config_text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m_unset = re.match(r"^#\s+(CONFIG_[A-Za-z0-9_]+)\s+is not set$", line)
        if m_unset:
            unset.add(m_unset.group(1))
            continue
        if line.startswith("#"):
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            values[k.strip()] = v.strip()
    return values, unset


def check_forbidden_patterns(data, patterns):
    for label, rx in patterns:
        m = rx.search(data)
        if m:
            raise RuntimeError(
                f"Forbidden {label} found in ROM at offset 0x{m.start():x}"
            )


def check_vboot_verify(rom_path):
    futility_out = run(["futility", "verify", str(rom_path)])
    for slot in ("VBLOCK_A", "VBLOCK_B"):
        if slot not in futility_out:
            raise RuntimeError(f"futility verify missing {slot}")
    body_ok = len(re.findall(r"Body verification succeeded", futility_out))
    if body_ok != 2:
        raise RuntimeError(
            f"Expected 2 vboot A/B body verifications, got {body_ok}"
        )


def check_redrix_rom(rom_path, fmd_path):
    data = rom_path.read_bytes()
    if len(data) != REDRIX_ROM_SIZE:
        raise RuntimeError(f"ROM size is {len(data)} bytes, expected {REDRIX_ROM_SIZE}")

    if data[EXPECTED_FMAP_OFFSET : EXPECTED_FMAP_OFFSET + 8] != b"__FMAP__":
        raise RuntimeError(f"Missing __FMAP__ signature at 0x{EXPECTED_FMAP_OFFSET:x}")

    layout_out = run(["cbfstool", str(rom_path), "layout", "-w"])
    sections = parse_cbfstool_layout(layout_out)
    if not sections:
        raise RuntimeError("Failed to parse sections from cbfstool layout -w")

    if fmd_path and fmd_path.exists():
        fmd_names = parse_fmd_region_names(fmd_path.read_text())
        missing = sorted(fmd_names - set(sections.keys()))
        if missing:
            raise RuntimeError(f"fmap.fmd regions missing from cbfstool layout: {', '.join(missing)}")

    if "RW_SECTION_B" not in sections:
        raise RuntimeError("Missing RW_SECTION_B in FMAP")
    rw_b_off, _ = sections["RW_SECTION_B"]
    if rw_b_off != EXPECTED_RW_SECTION_B_OFFSET:
        raise RuntimeError(
            f"RW_SECTION_B offset is 0x{rw_b_off:x}, expected 0x{EXPECTED_RW_SECTION_B_OFFSET:x}"
        )

    if "SMMSTORE" not in sections:
        raise RuntimeError("Missing SMMSTORE in FMAP")
    smm_off, smm_size = sections["SMMSTORE"]
    if smm_off % SMMSTORE_ALIGN != 0:
        raise RuntimeError(f"SMMSTORE offset 0x{smm_off:x} is not 64 KiB aligned")
    if smm_size < MIN_SMMSTORE_SIZE:
        raise RuntimeError(f"SMMSTORE size 0x{smm_size:x} is smaller than 0x{MIN_SMMSTORE_SIZE:x}")

    for name, (exp_off, exp_size) in EXPECTED_EMPTY_REGIONS.items():
        if name not in sections:
            raise RuntimeError(f"Missing expected region '{name}' in FMAP")
        off, size = sections[name]
        if (off, size) != (exp_off, exp_size):
            raise RuntimeError(
                f"Region '{name}' is at 0x{off:x}+0x{size:x}, expected 0x{exp_off:x}+0x{exp_size:x}"
            )
        chunk = data[off : off + size]
        if any(b != 0xFF for b in chunk):
            raise RuntimeError(
                f"Region '{name}' (0x{off:x}..0x{off + size:x}) is not all 0xff"
            )

    check_forbidden_patterns(data, REDRIX_FORBIDDEN_ROM_PATTERNS)

    futility_out = run(["futility", "show", str(rom_path)])
    if VBOOT_DEVKEY_ROOT_SHA1 not in futility_out:
        raise RuntimeError(
            f"GBB root key does not match public vboot devkey ({VBOOT_DEVKEY_ROOT_SHA1})"
        )
    for slot in ("VBLOCK_A", "VBLOCK_B"):
        if f"Keyblock:                {slot}" not in futility_out and slot not in futility_out:
            raise RuntimeError(f"futility show missing {slot}")
    valid_sigs = len(re.findall(r"Signature:\s+valid", futility_out))
    body_ok = len(re.findall(r"Body verification succeeded\.", futility_out))
    if valid_sigs < 2 or body_ok < 2:
        raise RuntimeError(
            f"Expected 2 valid vboot A/B signatures and body verifications, "
            f"got signatures={valid_sigs}, body_ok={body_ok}"
        )


def check_apu_rom(rom_path):
    data = rom_path.read_bytes()
    if len(data) != APU_ROM_SIZE:
        raise RuntimeError(f"ROM size is {len(data)} bytes, expected {APU_ROM_SIZE}")
    check_forbidden_patterns(data, (HOME_DEV_PATTERN,))
    check_vboot_verify(rom_path)


def check_cwwk_rom(rom_path):
    data = rom_path.read_bytes()
    if len(data) != CWWK_ROM_SIZE:
        raise RuntimeError(f"ROM size is {len(data)} bytes, expected {CWWK_ROM_SIZE}")
    # First 0x600000 bytes (SI_DESC + SI_ME) must be unpopulated (0xff) in the
    # BIOS-region-only image so no IFD/ME binary is ever leaked.
    if any(b != 0xFF for b in data[:CWWK_RESERVED_IFD_ME_SIZE]):
        raise RuntimeError(
            f"Reserved SI_DESC+SI_ME region (0x0..0x{CWWK_RESERVED_IFD_ME_SIZE:x}) is not all 0xff"
        )
    check_forbidden_patterns(data, (HOME_DEV_PATTERN,))
    check_vboot_verify(rom_path)


def check_redrix_config(config_path):
    text = config_path.read_text()
    values, _unset = parse_kconfig(text)

    for forbidden in (
        "CONFIG_HAVE_IFD_BIN",
        "CONFIG_HAVE_ME_BIN",
        "CONFIG_EC_GOOGLE_CHROMEEC_FIRMWARE_EXTERNAL",
    ):
        if values.get(forbidden) in ("y", "m"):
            raise RuntimeError(f"{forbidden} must not be set (got {values.get(forbidden)!r})")

    for required in (
        "CONFIG_VBOOT",
        "CONFIG_VBOOT_SLOTS_RW_AB",
        "CONFIG_VBOOT_EARLY_EC_SYNC",
        "CONFIG_GBB_FLAG_DISABLE_EC_SOFTWARE_SYNC",
        "CONFIG_VBOOT_VBNV_CMOS",
        "CONFIG_VBOOT_VBNV_CMOS_BACKUP_TO_FLASH",
        "CONFIG_PAYLOAD_IS_UEFI",
        "CONFIG_SMMSTORE",
        "CONFIG_DRIVERS_EFI_VARIABLE_STORE",
        "CONFIG_USE_UEFI_VARIABLE_STORE",
        "CONFIG_DRIVERS_OPTION_CFR",
        "CONFIG_DRIVERS_OPTION_CFR_ENABLED",
        "CONFIG_TPM_GOOGLE_CR50",
        "CONFIG_TPM_MEASURED_BOOT",
        "CONFIG_TPM_LOG_TPM2",
    ):
        if values.get(required) != "y":
            raise RuntimeError(f"{required} must be y (got {values.get(required)!r})")

    for key_opt in REQUIRED_DEVKEY_CONFIGS:
        val = values.get(key_opt, "")
        if not val.startswith('"$(VBOOT_SOURCE)/tests/devkeys/'):
            raise RuntimeError(f"{key_opt} must use devkeys, got {val!r}")

    expected_vbt = '"src/mainboard/$(MAINBOARDDIR)/variants/$(VARIANT_DIR)/data.vbt"'
    if values.get("CONFIG_INTEL_GMA_VBT_FILE") != expected_vbt:
        raise RuntimeError(
            f"CONFIG_INTEL_GMA_VBT_FILE must be {expected_vbt}, got {values.get('CONFIG_INTEL_GMA_VBT_FILE')!r}"
        )

    if "/home/dev" in text:
        raise RuntimeError("Found /home/dev path in coreboot.config")
    for line in text.splitlines():
        if re.search(r"(ro_vpd\.bin|redrix-blobs|vpdBin)", line, re.IGNORECASE):
            raise RuntimeError(f"Found local VPD input reference in coreboot.config: {line}")

    print("coreboot.config verified")


def check_generic_config(config_path):
    text = config_path.read_text()
    if "/home/dev" in text:
        raise RuntimeError(f"Found /home/dev path in {config_path}")
    print(f"{config_path.name} verified")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "target",
        help="Path to build output directory (containing coreboot.rom, coreboot.config, fmap.fmd) or coreboot.rom",
    )
    parser.add_argument(
        "--board",
        choices=("redrix", "apu2", "apu3", "cwwk"),
        default="redrix",
        help="Target board profile to validate (default: redrix)",
    )
    parser.add_argument("--config", help="Path to coreboot.config")
    parser.add_argument("--fmap", help="Path to fmap.fmd")
    parser.add_argument(
        "--require-payload-is-uefi",
        action="store_true",
        help="Assert CONFIG_PAYLOAD_IS_UEFI=y in coreboot.config",
    )
    args = parser.parse_args()

    target = Path(args.target)
    if target.is_dir():
        rom_path = target / "coreboot.rom"
        config_path = Path(args.config) if args.config else target / "coreboot.config"
        fmd_path = Path(args.fmap) if args.fmap else target / "fmap.fmd"
    else:
        rom_path = target
        config_path = Path(args.config) if args.config else target.parent / "coreboot.config"
        fmd_path = Path(args.fmap) if args.fmap else target.parent / "fmap.fmd"

    if not rom_path.exists():
        raise RuntimeError(f"ROM not found: {rom_path}")

    if args.board == "redrix":
        if not config_path.exists():
            raise RuntimeError(f"Config not found: {config_path}")
        check_redrix_rom(rom_path, fmd_path)
        check_redrix_config(config_path)
    elif args.board in ("apu2", "apu3"):
        check_apu_rom(rom_path)
        if config_path.exists():
            check_generic_config(config_path)
        elif args.config:
            raise RuntimeError(f"Config not found: {config_path}")
    elif args.board == "cwwk":
        check_cwwk_rom(rom_path)
        if config_path.exists():
            check_generic_config(config_path)
        elif args.config:
            raise RuntimeError(f"Config not found: {config_path}")

    print(f"ROM verification passed ({args.board}): {rom_path}")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
