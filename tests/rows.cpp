// SPDX-License-Identifier: MIT
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <vector>
#include "rowsse.inc"

static unsigned calls;
static void counted(const void *src, void *dst, unsigned long size, bool narrow) {
    ++calls;
    assert(size && !(size%64));
    nvIopRowSSE(src, dst, size, narrow);
}
static void copy(const unsigned *src, unsigned *d, unsigned spr, unsigned dpr,
                 unsigned h, bool l10r, bool gpuCopied, bool gIopSse) {
    const unsigned words = std::min(spr, dpr);
    #define nvIopRowSSE counted
    #include "copy.inc"
    #undef nvIopRowSSE
}

static void run(unsigned spr, unsigned dpr, unsigned h, unsigned offset,
                bool narrow, bool gpu, bool simd) {
    constexpr unsigned guard = 32;
    std::vector<unsigned> input(spr*h+guard*2);
    std::vector<unsigned> output(dpr*h+guard*2,0xbaadf00d);
    auto expected = output;
    unsigned *src = input.data()+guard+offset;
    unsigned *dst = output.data()+guard+offset;
    for (unsigned i=0; i<spr*h; ++i) src[i] = i*2654435761u;
    if (!gpu) {
        for (unsigned y=0; y<h; ++y) {
            for (unsigned x=0; x<std::min(spr,dpr); ++x) {
                unsigned v=src[y*spr+x];
                unsigned color=0xff000000;
                for (unsigned c=0; c<3; ++c)
                    color |= ((v>>(c*10+2))&255)<<(c*8);
                expected[guard+offset+y*dpr+x] = narrow ? color : v;
            }
        }
    }
    calls=0;
    copy(src,dst,spr,dpr,h,narrow,gpu,simd);
    assert(output==expected);
    if (simd && !gpu && !offset && spr==dpr && !(spr%16))
        assert(calls==(h+7)/8);
    if (gpu || !simd) assert(!calls);
}

struct Samples {
    int different;
    mutable int reads=0;
    unsigned operator[](int i) const { ++reads; return i==different; }
};
static void sample(int different, bool log) {
    Samples src{different};
    const unsigned h=16, w=16, spr=16, n=log ? 1 : 100, nh=1, gIopK6Logs=0;
    #include "samples.inc"
    assert((varied!=0)==(different!=-1));
    assert(nz==varied);
    if (log || different==-1) assert(src.reads==65);
    else if (different==17) assert(src.reads==2);
}

int main() {
    for (bool narrow : {false,true}) {
        run(1920,1920,1200,0,narrow,false,true);
        run(2560,2560,1440,0,narrow,false,true);
        for (unsigned h : {1,7,8,9,15,16,17})
            for (unsigned stride : {1,15,16,17,32,48,52,64})
                for (unsigned offset : {0,1,2,3})
                    for (bool simd : {false,true}) {
                        run(stride,stride,h,offset,narrow,false,simd);
                        run(stride,stride+4,h,offset,narrow,false,simd);
                        run(stride+4,stride,h,offset,narrow,false,simd);
                        run(stride,stride,h,offset,narrow,true,simd);
                    }
    }
    for (bool log : {false,true})
        for (int pixel : {-1,17,255}) sample(pixel,log);
    puts("PASS 3,588 pixel comparisons including Yoga and OMEN sizes, guards, fallback and blank detection");
}
