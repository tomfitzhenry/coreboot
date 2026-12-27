# `tomfitzhenry/coreboot`

Upstream coreboot (`26.12`) + [CrabEFI](https://github.com/ArthurHeymans/CrabEFI)
UEFI firmware for the HP Elite Dragonfly Chromebook (`redrix`) and a parallel
QEMU Q35 target verified with a NixOS VM test.

## Branch Model

This repository uses [`git-loom`](https://github.com/narnaud/git-loom) to keep
upstreamable coreboot patches separate from Nix build and CI files (see
[`loom/README.md`](loom/README.md)):

- `feat/*`, `fix/*`: pure, linear coreboot branches on top of `26.12` with
  `Signed-off-by:` and Gerrit `Change-Id:` trailers.
- `local-ci`: Nix flake (`flake.nix`), inlined nixpkgs derivations under `nix/`
  (temporary while targeting upstream `NixOS/nixpkgs/nixos-unstable` pending
  upstream nixpkgs PRs), `redrix-vboot.fmd`, `test-qemu-q35.nix`, `loom/`, and
  `README.md` (touches zero coreboot source files).
- `lab/integration` (default branch): first-parent `--no-ff` weave of all
  branches in `loom/loom.toml`.

Legacy board branches and tags (`apu2-*`, `cwwk-*`, `cyan-*`, `tom`, `master`,
`main`) are preserved untouched and denylisted from `loom/weave.sh` and CI.

## Building and Verification

```bash
nix build .#redrix
nix build .#qemu-q35
nix flake check -L
```

`nix flake check` runs the QEMU Q35 NixOS VM boot test (`qemu-q35-boot`),
ROM layout/privacy/devkey validation (`redrix-verify`), and hermetic `git-loom`
tests (`loom-tests`).

## Flashing `redrix` (`redrix-vboot.fmd`)

Default builds are VPD-free, IFD/ME-free, use upstream coreboot `data.vbt`, and
are signed with public `vboot_reference` devkeys (`tests/devkeys/`). `SI_DESC`,
`SI_ME`, `RO_VPD`, and `SMMSTORE` are all `0xff` in published ROMs. No `ecrw`
blob is bundled (`CONFIG_GBB_FLAG_DISABLE_EC_SOFTWARE_SYNC=y` keeps the stock
EC firmware untouched).

### Initial Flash (Preserving Factory `SI_DESC`, `SI_ME`, and `RO_VPD`)

Always keep a full stock SPI backup off-repo before flashing.

Option A: flash via `--fmap` excluding `RO_VPD` (keeps factory `SI_DESC`,
`SI_ME`, and `RO_VPD` on flash untouched):

```bash
sudo flashrom -p raiden_debug_spi:target=AP \
  --fmap -i RW_SECTION_A -i RW_SECTION_B -i RO_SECTION \
  -w result/coreboot.rom
```

Option B: splice your local 16 KiB factory `RO_VPD` (serial number and speaker
calibration) into a local build via `vpdBin` and write the IFD `bios` region:

```bash
nix develop -c cbfstool stock-redrix.rom read -r RO_VPD -f /tmp/ro_vpd.bin
nix build --impure --expr '(builtins.getFlake (toString ./.)).lib.x86_64-linux.mkRedrix { vpdBin = /tmp/ro_vpd.bin; }'
sudo flashrom -p raiden_debug_spi:target=AP --ifd -i bios -w result/coreboot.rom
```

Never commit `ro_vpd.bin`, stock ROM dumps, or private signing keys to git.

### Subsequent A/B Updates

Update a single vboot RW slot while preserving `RW_MISC`, `RW_MRC_CACHE`,
`SMMSTORE` (UEFI variables and CFR settings), `RO_VPD`, `SI_DESC`, and `SI_ME`:

```bash
sudo flashrom -p raiden_debug_spi:target=AP --fmap -i RW_SECTION_A -w result/coreboot.rom
# or
sudo flashrom -p raiden_debug_spi:target=AP --fmap -i RW_SECTION_B -w result/coreboot.rom
```

## Redistributability & Signing

- Only `intel-fsp` and `microcode-intel` (both `unfreeRedistributableFirmware`)
  are enabled in `allowUnfreePredicate`.
- Default images are signed with public vboot devkeys; verified boot integrity
  for personal hardware requires enrolling your own keys out-of-band.
- Future boards that require non-redistributable binary blobs will remain
  excluded from public tagged releases (`redrix-*`).

## Sending Feature Branches to Coreboot Gerrit

Every `upstream = true` branch in `loom/loom.toml` is a clean linear series on
top of `26.12`:

```bash
git checkout feat/cfr-uefi-payload
git push https://review.coreboot.org/coreboot HEAD:refs/for/main
```
