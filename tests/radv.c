// SPDX-License-Identifier: MIT
// Transport double. Exercise the production handshake and layout readback.
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "navi48_native_abi.h"

#ifdef FULL_MESA
#include "ac_darwin_drm.c"
#else
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define AMDGPU_FAMILY_GC_11_0_1 1
#define AMDGPU_FAMILY_GC_11_5_0 2
#define AMDGPU_FAMILY_GC_12_0_0 3
struct drm_amdgpu_info_device {
    uint32_t device_id, family;
    uint64_t virtual_address_offset, virtual_address_max, high_va_offset, high_va_max;
};
struct amdgpu_device {
    const char *name;
    struct drm_amdgpu_info_device dev;
    uint32_t mmr_reg_count, mmr_regs[3];
};
struct acd_core {
    uint32_t minor, krackan_gb;
    struct acd_kext *kext;
};
struct acd_device { const struct amdgpu_device *canned; struct acd_core *core; };
#include "abi.inc"
#endif
struct acd_kext { struct n48n_info info; int error; };
int acd_kext_hello(struct acd_kext *k, struct acd_hello *h) {
    (void)k;
    *h = (struct acd_hello){.abi=N48N_ABI_VERSION, .max_ibs=N48N_MAX_IBS, .vmid=8};
    return 0;
}
int acd_kext_query_info(struct acd_kext *k, struct n48n_info *out) {
    *out = k->info;
    return k->error;
}
int acd_kext_read_regs(struct acd_kext *k, uint32_t reg, uint32_t n, uint32_t *out) {
    (void)k; (void)reg; (void)n; (void)out;
    abort(); // No privileged fallback during Krackan enumeration
}
#ifndef FULL_MESA
#include "radv.inc"
#endif

void simulate(const void *wire, unsigned expected) {
    struct acd_kext k = {0};
    memcpy(&k.info, wire, sizeof(k.info));
    k.info.va_low_last = 0x7fffffffffff;
    k.info.reserved[0] = 77;
    k.info.va_high_first = 0xffff800000000000ull;
    k.info.va_high_last = UINT64_MAX;
#ifdef FULL_MESA
    const struct amdgpu_device *profile = acd_canned_device();
    assert(profile && !strcmp(profile->name, "krackan1"));
    struct amdgpu_device d = *profile;
#else
    struct amdgpu_device d = {
        .name = ACD_DEFAULT_CANNED,
        .dev = {.device_id=0x1114, .family=AMDGPU_FAMILY_GC_11_5_0,
                .virtual_address_offset=0x10000, .virtual_address_max=0x800000000000},
        .mmr_reg_count=1, .mmr_regs={0x263e, UINT32_MAX, 0x142}
    };
#endif
    struct acd_core core = {.kext=&k};
    struct acd_device dev = {.canned=&d, .core=&core};
    assert(acd_canned_gc_version(&d) == 0xb0502);
    assert(!acd_native_handshake(&k, &d, &core));
    uint32_t result = 0;
#ifdef FULL_MESA
    struct drm_amdgpu_info request = {
        .query=AMDGPU_INFO_READ_MMR_REG, .return_pointer=(uintptr_t)&result,
        .return_size=sizeof(result), .read_mmr_reg={.dword_offset=0x263e, .count=1, .instance=UINT32_MAX}
    };
    assert(!acd_info(&dev, &request));
#else
    info_read_mmr_reg(&d, 0x263e, 1, UINT32_MAX, &result, core.krackan_gb);
#endif
    assert(result == expected && acd_canned_gb_addr_config(&d) == 0x142);
    assert(acd_vcn(&dev, &result) && result == 77);
    k.info.flags &= ~N48N_INFO_VCN;
    assert(!acd_vcn(&dev, NULL));
    printf("PASS krackan1 layout 0x%x and VCN gating\n", expected);

    k.info.flags = 0;
    k.info.gb_addr_config = 0x142;
    assert(!acd_native_handshake(&k, &d, &core)); // original Yoga kext
    assert(core.krackan_gb == 0x142);
    // Ambiguous old Strix constant: refused unless the user sets the override.
    const char *env = getenv("RADV_DARWIN_ALLOW_ADDRCFG");
    const bool override = env && !strcmp(env, "1");
    k.info.gb_addr_config = 0x242;
    assert(acd_native_handshake(&k, &d, &core) == (override ? 0 : -ENODEV));
    assert(core.krackan_gb == (override ? 0x242u : 0x142u));
    // Unknown values stay refused, sampled or not, with or without the override.
    const unsigned invalid[] = {0, 0xffffffff, 0x342};
    for (unsigned i=0; i<2*ARRAY_SIZE(invalid); i++) {
        k.info.flags = i & 1 ? N48N_INFO_GB_SAMPLED : 0;
        k.info.gb_addr_config = invalid[i/2];
        assert(acd_native_handshake(&k, &d, &core) == -ENODEV);
    }
    k.info.flags = N48N_INFO_GB_SAMPLED;
    k.info.gb_addr_config = expected;
    k.info.gc_version = 0xb0500;
    assert(acd_native_handshake(&k, &d, &core) == -ENODEV);
    k.info.gc_version = 0xb0502;
    k.info.va_low_last = 0;
    assert(acd_native_handshake(&k, &d, &core) == -ENODEV);
    k.error = -EIO;
    assert(acd_native_handshake(&k, &d, &core) == -EIO);
}
