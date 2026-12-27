# coreboot + CrabEFI

Personal coreboot (`26.12`) + [CrabEFI](https://github.com/ArthurHeymans/CrabEFI) vboot images, maintained with `git-loom` (see [`loom/README.md`](loom/README.md)).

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
