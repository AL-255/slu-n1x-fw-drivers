// SPDX-License-Identifier: GPL-2.0
/*
 * Dynamic IORT RMR ZONE_DEVICE memmap shim for Microsoft Surface Laptop Ultra
 * (NVIDIA N1X / GB20B).
 *
 * Surface Laptop Ultra's Project Mu UEFI declares GPU carveout regions in
 * ACPI IORT RMR nodes without listing them in the EFI Memory Map. Without
 * struct page entries, nvidia.ko's vmap() fails with a WARN and nvidia-modeset
 * oopses in nvSetupOutputLUT5() (NVIDIA/open-gpu-kernel-modules#1458).
 *
 * This module walks the live ACPI IORT table at load time and creates
 * MEMORY_DEVICE_PRIVATE struct pages via memremap_pages() for every RMR range
 * that lacks valid PFNs, regardless of firmware carveout size (4/16/62.5 GiB).
 */
#define pr_fmt(fmt) "slu_n1x_carveout: " fmt

#include <linux/acpi.h>
#include <linux/io.h>
#include <linux/memremap.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/slab.h>

#define MAX_RMR_MAPS 16

struct rmr_mapping {
	struct dev_pagemap pgmap;
	void *vaddr;
	u64 base;
	u64 size;
};

static struct rmr_mapping *rmr_maps[MAX_RMR_MAPS];
static int rmr_map_count;

static void slu_carveout_folio_free(struct folio *folio)
{
}

static vm_fault_t slu_carveout_migrate_to_ram(struct vm_fault *vmf)
{
	return VM_FAULT_SIGBUS;
}

static const struct dev_pagemap_ops slu_carveout_pgmap_ops = {
	.folio_free = slu_carveout_folio_free,
	.migrate_to_ram = slu_carveout_migrate_to_ram,
};

static int map_rmr_range(u64 base, u64 length)
{
	u64 aligned_base = ALIGN_DOWN(base, PAGE_SIZE);
	u64 aligned_end = ALIGN(base + length, PAGE_SIZE);
	u64 aligned_len = aligned_end - aligned_base;
	unsigned long start_pfn = PHYS_PFN(aligned_base);
	unsigned long end_pfn = PHYS_PFN(aligned_end);
	unsigned long pfn;
	bool any_missing = false;
	bool any_valid = false;
	struct rmr_mapping *m;

	if (rmr_map_count >= MAX_RMR_MAPS) {
		pr_warn("max RMR mappings (%d) reached; skipping 0x%llx+0x%llx\n",
			MAX_RMR_MAPS, base, length);
		return -ENOSPC;
	}

	for (pfn = start_pfn; pfn < end_pfn; pfn += (SZ_2M >> PAGE_SHIFT)) {
		if (pfn_valid(pfn))
			any_valid = true;
		else
			any_missing = true;
	}

	if (!any_missing) {
		pr_info("RMR 0x%llx-0x%llx (%llu MiB) already has valid PFNs; skipping\n",
			aligned_base, aligned_end - 1, aligned_len >> 20);
		return 0;
	}

	if (any_valid) {
		pr_warn("RMR 0x%llx-0x%llx partially overlaps valid PFNs; mapping missing sub-ranges\n",
			aligned_base, aligned_end - 1);
		/* Walk in 2 MiB chunks to avoid colliding with existing memmap */
		pfn = start_pfn;
		while (pfn < end_pfn) {
			unsigned long seg_start, seg_end;

			while (pfn < end_pfn && pfn_valid(pfn))
				pfn++;
			if (pfn >= end_pfn)
				break;
			seg_start = pfn;
			while (pfn < end_pfn && !pfn_valid(pfn))
				pfn++;
			seg_end = pfn;
			map_rmr_range(PFN_PHYS(seg_start),
				      PFN_PHYS(seg_end - seg_start));
		}
		return 0;
	}

	m = kzalloc(sizeof(*m), GFP_KERNEL);
	if (!m)
		return -ENOMEM;

	m->base = aligned_base;
	m->size = aligned_len;
	m->pgmap.type = MEMORY_DEVICE_PRIVATE;
	m->pgmap.ops = &slu_carveout_pgmap_ops;
	m->pgmap.owner = THIS_MODULE;
	m->pgmap.nr_range = 1;
	m->pgmap.range.start = aligned_base;
	m->pgmap.range.end = aligned_end - 1;

	m->vaddr = memremap_pages(&m->pgmap, NUMA_NO_NODE);
	if (IS_ERR(m->vaddr)) {
		int err = PTR_ERR(m->vaddr);

		pr_err("memremap_pages(0x%llx-0x%llx) failed: %d\n",
		       aligned_base, aligned_end - 1, err);
		kfree(m);
		return err;
	}

	rmr_maps[rmr_map_count++] = m;
	pr_info("created ZONE_DEVICE memmap for IORT RMR 0x%llx-0x%llx (%llu MiB, pfn_valid=%d)\n",
		aligned_base, aligned_end - 1, aligned_len >> 20,
		pfn_valid(start_pfn));
	return 0;
}

static int __init slu_n1x_carveout_init(void)
{
	struct acpi_table_header *tbl = NULL;
	struct acpi_table_iort *iort;
	struct acpi_iort_node *node;
	acpi_status status;
	u32 i;
	u8 *end;

	status = acpi_get_table(ACPI_SIG_IORT, 0, &tbl);
	if (ACPI_FAILURE(status) || !tbl) {
		pr_info("no ACPI IORT table found\n");
		return 0;
	}

	iort = (struct acpi_table_iort *)tbl;
	end = (u8 *)tbl + tbl->length;
	node = (struct acpi_iort_node *)((u8 *)tbl + iort->node_offset);

	for (i = 0; i < iort->node_count && (u8 *)node < end; i++) {
		if (node->type == ACPI_IORT_NODE_RMR) {
			struct acpi_iort_rmr *rmr =
				(struct acpi_iort_rmr *)node->node_data;
			struct acpi_iort_rmr_desc *desc =
				(struct acpi_iort_rmr_desc *)((u8 *)node +
							      rmr->rmr_offset);
			u32 r;

			for (r = 0; r < rmr->rmr_count; r++) {
				if ((u8 *)(desc + 1) > end)
					break;
				pr_info("IORT RMR[%u] range[%u]: base=0x%llx len=0x%llx (%llu MiB)\n",
					i, r, desc->base_address, desc->length,
					desc->length >> 20);
				map_rmr_range(desc->base_address, desc->length);
				desc++;
			}
		}
		if (!node->length)
			break;
		node = (struct acpi_iort_node *)((u8 *)node + node->length);
	}

	acpi_put_table(tbl);
	return 0;
}

static void __exit slu_n1x_carveout_exit(void)
{
	int i;

	for (i = 0; i < rmr_map_count; i++) {
		if (rmr_maps[i]) {
			memunmap_pages(&rmr_maps[i]->pgmap);
			kfree(rmr_maps[i]);
			rmr_maps[i] = NULL;
		}
	}
	rmr_map_count = 0;
}

module_init(slu_n1x_carveout_init);
module_exit(slu_n1x_carveout_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Dynamic IORT RMR ZONE_DEVICE memmap for Surface Laptop Ultra (NVIDIA N1X)");
