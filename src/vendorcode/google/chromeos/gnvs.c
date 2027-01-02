/* SPDX-License-Identifier: GPL-2.0-only */

#include <acpi/acpi.h>
#include <acpi/acpigen.h>
#include <bootmode.h>
#include <bootstate.h>
#include <types.h>
#include <string.h>
#include <stdlib.h>
#include <cbfs.h>
#include <cbmem.h>
#include <console/console.h>
#include <ec/google/chromeec/ec.h>
#include <fmap.h>
#include <security/vboot/misc.h>
#include <security/vboot/vbnv.h>
#include <security/vboot/vboot_common.h>
#include <smbios.h>
#include <vb2_api.h>

#include "chromeos.h"
#include "gnvs.h"

#define BINF_ACTIVE_MAINFW_RECOVERY	0
#define BINF_ACTIVE_MAINFW_RW_A		1
#define BINF_ACTIVE_MAINFW_RW_B		2

#define BINF_MAINFW_TYPE_RECOVERY	0
#define BINF_MAINFW_TYPE_NORMAL		1
#define BINF_MAINFW_TYPE_DEVELOPER	2

#define CHSW_RECOVERY_X86		(1 << 1)
#define CHSW_DEVELOPER_SWITCH		(1 << 5)
#define CHSW_FIRMWARE_WP		(1 << 9)

static struct chromeos_acpi *chromeos_acpi;

static size_t chromeos_fmap_region(const char *region, uintptr_t *base)
{
	struct region_device rdev;

	if (fmap_locate_area_as_rdev(region, &rdev))
		return 0;

	*base = (uintptr_t)rdev_mmap_full(&rdev);

	return region_device_sz(&rdev);
}

static void chromeos_read_fmap_str(const char *region, u8 *dst, size_t dst_size)
{
	struct region_device rdev;
	size_t len;

	if (!dst_size || fmap_locate_area_as_rdev(region, &rdev))
		return;

	len = MIN(region_device_sz(&rdev), dst_size - 1);
	if (rdev_readat(&rdev, dst, 0, len) == len)
		dst[len] = '\0';
}

static void chromeos_read_gbb_hwid(u8 *dst, size_t dst_size)
{
	struct region_device rdev;
	struct {
		u8 signature[4];
		u16 major_version;
		u16 minor_version;
		u32 header_size;
		u32 flags;
		u32 hwid_offset;
		u32 hwid_size;
	} __packed hdr;
	size_t len;

	if (!dst_size || fmap_locate_area_as_rdev("GBB", &rdev))
		return;

	if (rdev_readat(&rdev, &hdr, 0, sizeof(hdr)) != sizeof(hdr))
		return;

	if (memcmp(hdr.signature, "$GBB", 4) != 0 || !hdr.hwid_size)
		return;

	len = MIN(hdr.hwid_size, dst_size - 1);
	if (rdev_readat(&rdev, dst, hdr.hwid_offset, len) == len)
		dst[len] = '\0';
}

static void chromeos_populate_vboot_acpi(struct chromeos_acpi *acpi)
{
#if CONFIG(VBOOT)
	struct vb2_context *ctx = vboot_get_context();
	const char *fwid_region;
	uintptr_t fmap_base = 0;

	if (vboot_recovery_mode_enabled()) {
		acpi->vbt1 = BINF_ACTIVE_MAINFW_RECOVERY;
		acpi->vbt7 = BINF_MAINFW_TYPE_RECOVERY;
		fwid_region = "RO_FRID";
	} else {
		if (vboot_is_firmware_slot_a(ctx)) {
			acpi->vbt1 = BINF_ACTIVE_MAINFW_RW_A;
			fwid_region = "RW_FWID_A";
		} else {
			acpi->vbt1 = BINF_ACTIVE_MAINFW_RW_B;
			fwid_region = "RW_FWID_B";
		}
		acpi->vbt7 = vboot_developer_mode_enabled() ?
			BINF_MAINFW_TYPE_DEVELOPER : BINF_MAINFW_TYPE_NORMAL;
	}

	acpi->vbt8 = vboot_check_recovery_request();

	if (vboot_recovery_mode_enabled())
		acpi->vbt3 |= CHSW_RECOVERY_X86;
	if (vboot_developer_mode_enabled())
		acpi->vbt3 |= CHSW_DEVELOPER_SWITCH;
	if (get_write_protect_state())
		acpi->vbt3 |= CHSW_FIRMWARE_WP;

	chromeos_read_gbb_hwid(acpi->vbt4, sizeof(acpi->vbt4));
	chromeos_read_fmap_str("RO_FRID", acpi->vbt6, sizeof(acpi->vbt6));
	chromeos_read_fmap_str(fwid_region, acpi->vbt5, sizeof(acpi->vbt5));

	if (chromeos_fmap_region("FMAP", &fmap_base) && fmap_base)
		acpi->vbt9 = fmap_base;
#endif
}

static void chromeos_init_chromeos_acpi(void *unused)
{
	size_t vpd_size;
	uintptr_t vpd_base = 0;

	chromeos_acpi = cbmem_add(CBMEM_ID_ACPI_CNVS, sizeof(struct chromeos_acpi));
	if (!chromeos_acpi)
		return;

	/* Retain CNVS contents on S3 resume path. */
	if (acpi_is_wakeup_s3())
		return;

	memset(chromeos_acpi, 0, sizeof(*chromeos_acpi));
	chromeos_populate_vboot_acpi(chromeos_acpi);

	vpd_size = chromeos_fmap_region("RO_VPD", &vpd_base);
	if (vpd_size && vpd_base) {
		chromeos_acpi->vpd_ro_base = vpd_base;
		chromeos_acpi->vpd_ro_size = vpd_size;
	}

	vpd_size = chromeos_fmap_region("RW_VPD", &vpd_base);
	if (vpd_size && vpd_base) {
		chromeos_acpi->vpd_rw_base = vpd_base;
		chromeos_acpi->vpd_rw_size = vpd_size;
	}
}

BOOT_STATE_INIT_ENTRY(BS_PRE_DEVICE, BS_ON_EXIT, chromeos_init_chromeos_acpi, NULL);

void chromeos_set_me_hash(u32 *hash, int len)
{
	if ((len*sizeof(u32)) > sizeof(chromeos_acpi->mehh))
		return;

	/* Copy to NVS. */
	if (chromeos_acpi)
		memcpy(chromeos_acpi->mehh, hash, len*sizeof(u32));
}

void chromeos_set_ramoops(void *ram_oops, size_t size)
{
	if (!chromeos_acpi)
		return;

	printk(BIOS_DEBUG, "Ramoops buffer: 0x%zx@%p.\n", size, ram_oops);
	chromeos_acpi->ramoops_base = (uintptr_t)ram_oops;
	chromeos_acpi->ramoops_len = size;
}

void smbios_type0_bios_version(uintptr_t address)
{
	if (!chromeos_acpi)
		return;
	/* Location of smbios_type0.bios_version() string filled with spaces. */
	chromeos_acpi->vbt10 = address;
}

void acpi_fill_cnvs(void)
{
	const struct opregion cnvs_op = OPREGION("CNVS", SYSTEMMEMORY, (uintptr_t)chromeos_acpi,
						 sizeof(*chromeos_acpi));

	if (!chromeos_acpi)
		return;

	acpigen_write_scope("\\");
	acpigen_write_opregion(&cnvs_op);
	acpigen_pop_len();

	chromeos_acpi_gpio_generate();
}
