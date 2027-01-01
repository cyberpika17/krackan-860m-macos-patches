// SPDX-License-Identifier: MIT
// Execute the real SDMA worker, with deterministic stops in copy and callback.
#include <atomic>
#include <cassert>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <mutex>
#include <thread>

using namespace std::chrono;
using SInt64 = long long;
using SInt32 = int;
using UInt32 = unsigned;
using IOReturn = int;
using event_t = void *;
using wait_result_t = int;
using thread_t = std::thread *;
enum { kNvMaxFB=5, kIOReturnSuccess=0, kIOReturnBusy=5, kIOReturnNoMemory=6,
       kIOReturnNotReady=8, KERN_SUCCESS=0, THREAD_UNINT=0,
       kMillisecondScale=1000000, kMicrosecondScale=1000 };
static uint64_t mach_absolute_time() {
    return duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
}
static void clock_interval_to_deadline(unsigned n, unsigned scale, uint64_t *end) {
    *end = mach_absolute_time() + uint64_t(n)*scale;
}
static void absolutetime_to_nanoseconds(uint64_t v, uint64_t *n) { *n = v; }
static void IOSleep(unsigned n) { std::this_thread::sleep_for(milliseconds(n)); }
struct IOLock { std::mutex m; std::condition_variable cv; };
static IOLock *IOLockAlloc() { return new IOLock; }
static void IOLockFree(IOLock *l) { delete l; }
static void IOLockLock(IOLock *l) { l->m.lock(); }
static void IOLockUnlock(IOLock *l) { l->m.unlock(); }
static std::atomic<bool> stopping;
struct Stop {};
static void IOLockSleep(IOLock *l, event_t, int) {
    std::unique_lock<std::mutex> guard(l->m, std::adopt_lock);
    if (stopping) throw Stop{};
    l->cv.wait_for(guard, milliseconds(2));
    guard.release();
}
static void IOLockSleepDeadline(IOLock *l, event_t, uint64_t deadline, int) {
    std::unique_lock<std::mutex> guard(l->m, std::adopt_lock);
    l->cv.wait_until(guard, steady_clock::time_point(nanoseconds(deadline)));
    guard.release();
}
static void IOLockWakeup(IOLock *l, event_t, bool) { l->cv.notify_all(); }
static bool OSCompareAndSwapPtr(void *old, void *v, void *volatile *p) {
    return __sync_bool_compare_and_swap(p, old, v);
}
static SInt64 OSAddAtomic64(SInt64 n, SInt64 *p) { return __sync_fetch_and_add(p,n); }
static void OSBitOrAtomic(UInt32 n, volatile UInt32 *p) { __sync_fetch_and_or(p,n); }
struct OSSymbol {
    static const OSSymbol *withCStringNoCopy(const char *) { static OSSymbol s; return &s; }
    void release() const {}
};
struct PhxScanArgsV3 { uint32_t magic, flags; int32_t callerPid; uint64_t targetSeq; };
struct Counted {
    std::atomic<int> refs{1};
    void retain() { assert(refs.fetch_add(1)>0); }
    void release() { assert(refs.fetch_sub(1)>0); }
};
using IOMemoryDescriptor = Counted;
static std::atomic<bool> holdCopy, holdSignal;
static std::atomic<int> copies, signals, stale;
struct IOService : Counted {
    int callPlatformFunction(const OSSymbol *, bool, void *, void *, void *, void *) {
        ++copies;
        while (holdCopy) IOSleep(1);
        return 0;
    }
};
static void nvAccelSdmaAsyncDrainPipe(const void *);
struct NVDisplayPipe : Counted {
    void release() {
        assert(refs>0);
        if (--refs==0) nvAccelSdmaAsyncDrainPipe(this);
    }
};
static void _ZN18IOAccelDisplayPipe26signalTransactionInterruptEPv(void *p, void *) {
    ++signals;
    while (holdSignal) IOSleep(1);
    if (!static_cast<NVDisplayPipe *>(p)->refs) ++stale;
}
static std::thread worker;
static int kernel_thread_start(void (*f)(void *,int), void *p, thread_t *out) {
    worker = std::thread([=] { try { f(p,0); } catch (Stop &) {} });
    *out = &worker;
    return 0;
}
static void thread_set_thread_name(thread_t, const char *) {}
static int gPhxBringupHasV3 = 1;
static volatile SInt32 gIopClientPid = 123;
static volatile bool gIopGpuShown[kNvMaxFB];
static volatile UInt32 gIopPipelineDisableMask;
static SInt64 gCntIopGpuCopies, gCntIopGpuBusy, gCntIopGpuFail, gCntIopAsyncSdma,
    gCntIopAsyncCross, gCntIopAsyncDrop, gCntIopOverlap, gIopCopyUs, gIopCopyUsSum, gIopCopyUsMax;
static uint64_t nvHeadVblSeq(unsigned) { return 1; }
static int nvHeadPipelineMode(unsigned) { return 3; }
static bool nvAccelQueryGpuSeq(IOService *, uint64_t *s) { *s=1; return true; }
#include "async.inc"

static void waitFor(const std::atomic<int> &value, int n) {
    for (int i=0; i<2000 && value!=n; ++i) IOSleep(1);
    assert(value==n);
}
int main() {
    for (bool overlap : {false,true}) {
        NVDisplayPipe pipe;
        IOService fb;
        IOMemoryDescriptor md[3];
        holdCopy = holdSignal = true;
        int start = copies;
        for (auto &frame : md) {
            assert(nvAccelSdmaAsyncStart(&pipe,&fb,0,&frame,64,8,256,nullptr,overlap));
            frame.release();
            waitFor(copies,start+1);
        }
        assert(md[1].refs==0);  // queued frame replaced
        pipe.release();
        fb.release();
        IOSleep(260);           // longer than the old drain deadline
        holdCopy = false;
        waitFor(signals,start+1);
        assert(pipe.refs==1 && fb.refs==1);
        holdSignal = false;
        waitFor(fb.refs,0);
        assert(!pipe.refs && signals==start+2 && !stale);
        assert(!md[0].refs && !md[2].refs && !gSdmaAs[0].pipe);
    }
    stopping = true;
    worker.join();
    IOLockFree(gSdmaAsLock);
    puts("PASS delayed SDMA, queued replacement, callback lifetime and teardown in both modes");
}
