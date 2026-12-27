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
