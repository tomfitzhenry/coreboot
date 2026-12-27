# coreboot + CrabEFI

Personal coreboot + [CrabEFI](https://github.com/ArthurHeymans/CrabEFI) vboot images, integrated into `lab/integration` via [`ci/integrate.py`](ci/integrate.py) (`git replay --contained` + `git merge-tree --write-tree`).

## Targets

- `apu2-vboot`, `apu3-vboot` — PC Engines APU2/APU3 (8 MiB vboot)
- `cwwk-adln-nas-vboot` — CWWK CW-ADLN-NAS Twin Lake (16 MiB BIOS-region-only vboot; flash BIOS region only)
- `redrix` — HP Elite Dragonfly Chromebook (32 MiB VPD-free devkey vboot; flash `--fmap -i RW_SECTION_A -i RW_SECTION_B -i RO_SECTION` or pass `vpdBin` to `lib.x86_64-linux.mkRedrix`)
- `qemu-q35` — QEMU Q35 test target

## Build & Check

```bash
nix build .#release    # all board ROMs + SHA256SUMS
nix build .#redrix     # single target
nix flake check
```

## Flashing vboot

Back up stock SPI flash first (`flashrom -p <prog> -r backup.rom`).

- **Initial flash:**
  - APU2/APU3: `flashrom -p internal -w coreboot.rom`
  - CWWK (BIOS region only): `flashrom -p <prog> --ifd -i bios -w coreboot.rom`
  - `redrix` (preserves factory `RO_VPD`): `flashrom -p raiden_debug_spi:target=AP --fmap -i RW_SECTION_A -i RW_SECTION_B -i RO_SECTION -w coreboot.rom`
- **A/B update** (write the inactive slot):
  `flashrom -p <prog> --fmap -i RW_SECTION_B -w coreboot.rom` (or `RW_SECTION_A`)
- **Switch A/B slot:**
  `crossystem mainfw_act` (check active slot), then `crossystem fw_try_next=B fw_try_count=1` (or `A`) and reboot.

## TPM 2.0 PCR banks

Coreboot's measured boot logs a single SHA-256 bank by default. Upstream CrabEFI requires the coreboot `SpecID` algorithm list to match the TPM's active PCR banks to run in hardware TPM mode; otherwise it falls back to log-only mode and leaves UEFI PCRs unextended.

Devices whose TPM ships with multiple active banks (such as Cr50 on `redrix`, which ships with SHA-1/256/384/512) need a one-time non-volatile reallocation to SHA-256 only:

```bash
tpm2_pcrallocate sha1:none+sha256:all+sha384:none+sha512:none
```

Followed by a cold reboot so the TPM applies the new allocation on `TPM2_Startup(CLEAR)`. On `redrix`, run this after a cold boot before S3 suspend (`CHROMEOS_DISABLE_PLATFORM_HIERARCHY_ON_RESUME` disables `TPM_RH_PLATFORM` on S3 resume). ChromeOS on TPM 2.0 also uses SHA-256 PCRs, and the allocation is reversible while `TPM_RH_PLATFORM` is enabled.
