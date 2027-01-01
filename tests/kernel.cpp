// SPDX-License-Identifier: MIT
// Stub the registry and MMIO, keeping the patched code and wire format.
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include "common/include/rdna3_chip.h"
#include "kernel/PhxBringup/PhxNativeABI.h"
#include "navi48_native_abi.h"

static_assert(sizeof(phxn_info) == sizeof(n48n_info));
static_assert(PHXN_INFO_GB_SAMPLED == N48N_INFO_GB_SAMPLED);
static_assert(PHXN_INFO_VCN == N48N_INFO_VCN);

#define IOLog(...) ((void)0)
// Keep the driver's log lines: start-up scripts search for the original wording.
static char logged[512];
#define PFBLOG(...) snprintf(logged + strlen(logged), sizeof(logged) - strlen(logged), __VA_ARGS__)
static bool said(const char *text) {
    const bool found = strstr(logged, text);
    logged[0] = 0;
    return found;
}
#define OSSafeReleaseNULL(o) do { delete (o); (o) = nullptr; } while (0)
static int gIODTPlane;
struct OSObject {};
struct OSString {
    static OSString *withCString(const char *) { return new OSString; }
    void release() { delete this; }
};
struct IORegistryEntry {
    bool present = false, writable = true, sync = true;
    static IORegistryEntry *fromPath(const char *, int);
    OSObject *copyProperty(const char *key) {
        assert(!strcmp(key, "phxfb-boot"));
        return present ? new OSObject : nullptr;
    }
    void removeProperty(const char *) { if (writable) present = false; }
    bool setProperty(const char *key, OSString *) {
        assert(!strcmp(key, "IONVRAM-FORCESYNCNOW-PROPERTY"));
        return sync;
    }
    void release() {}
} options;
IORegistryEntry *IORegistryEntry::fromPath(const char *, int) { return &options; }
#include "panel.inc"

struct Map {
    unsigned length = 0x263f * 4;
    unsigned getLength() const { return length; }
};

struct PhxBringup {
    const rdna3_chip *chip = rdna3_chip_for_pci(0x1114);
    Map map;
    Map *mmio = &map;
    bool mmioBase = true;
    unsigned value = 0, reads = 0, flip = 0; // flip: bits that differ on every second read
    const rdna3_chip *chipProfile() const { return chip; }
    unsigned rreg(unsigned reg) {
        assert(reg == 0x263e && mmioBase && mmio && map.length >= 4 * (reg + 1));
        return ++reads % 2 ? value : value ^ flip;
    }
    bool sampleKrackanGbLocked();
    #include "fields.inc"
    phxn_info query() const {
        auto *owner = this;
        phxn_info inf{};
        inf.flags = PHXN_INFO_VCN;
        #include "query.inc"
        return inf;
    }
};
#include "sample.inc"

extern "C" void simulate(const void *, unsigned expected);
int main() {
    assert(!consumeOptionalBootArming());
    options.present = true;
    assert(consumeOptionalBootArming());
    assert(said("NVRAM phxfb-boot consumed (removed and committed)"));
    assert(!consumeOptionalBootArming()); // next boot, no reinjection
    assert(!said("phxfb-boot"));
    options = {true, false, true};
    assert(!consumeOptionalBootArming());
    assert(said("NVRAM phxfb-boot consumed (still set (non-writable NVRAM))"));
    options = {true, true, false};
    assert(consumeOptionalBootArming()); // key removed: the sync result is logged, never decisive
    assert(!options.present && said("sync request not confirmed"));
    options = {true, false, false};
    assert(!consumeOptionalBootArming());
    puts("PASS panel one-shot, missing key, stuck key refused, sync failure not decisive");

    PhxBringup b;
    assert(b.query().gb_addr_config == 0 && b.reads == 0);
    b.value = 0x142;
    b.mmioBase = false;
    assert(!b.sampleKrackanGbLocked());
    b.mmioBase = true;
    --b.map.length;
    assert(!b.sampleKrackanGbLocked() && b.reads == 0);
    b.chip = rdna3_chip_for_pci(0x150e);
    assert(b.sampleKrackanGbLocked() && b.reads == 0);
    assert(b.query().gb_addr_config == 0x242 && !(b.query().flags & PHXN_INFO_GB_SAMPLED));
    puts("PASS short/missing BAR and unchanged Strix path");

    for (unsigned value : {0u, 0xffffffffu, 0x342u, 0x142u, 0x242u}) {
        PhxBringup k;
        k.value = value;
        bool ok = value == 0x142 || value == 0x242;
        assert(k.sampleKrackanGbLocked() == ok);
        if (!ok) {
            assert(!k.sampledGb());
            continue;
        }
        assert(k.sampleKrackanGbLocked());
        auto info = k.query();
        assert(info.gb_addr_config == value && (info.flags & PHXN_INFO_GB_SAMPLED));
        assert(k.reads == 4); // two reads per sample
        simulate(&info, value);
        k.flip = 0x300; // first read matches the stored sample, the reread does not
        assert(!k.sampleKrackanGbLocked() && k.sampledGb() == value);
        k.flip = 0;
        k.value ^= 0x300;
        assert(!k.sampleKrackanGbLocked() && k.sampledGb() == value);
    }
    for (unsigned value : {0x142u, 0x242u}) {
        PhxBringup k;
        k.value = value;
        k.flip = 0x300; // both reads are known layouts, but they differ
        assert(!k.sampleKrackanGbLocked() && !k.sampledGb() && k.reads == 2);
        assert(!k.query().gb_addr_config && !(k.query().flags & PHXN_INFO_GB_SAMPLED));
    }
    puts("PASS two consecutive reads that differ refuse adoption");
    puts("PASS simulated queue handoff, QueryInfo, RADV handshake and layout readback");
}
