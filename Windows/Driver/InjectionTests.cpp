// Portable single-threaded checks of the same queue used by WaveRT.
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstring>
using ULONG = uint32_t;
using UCHAR = unsigned char;
using KSPIN_LOCK = int;
using KIRQL = int;
using std::min;
void KeInitializeSpinLock(int*) {}
void KeAcquireSpinLock(int*, int* irql) { *irql = 0; }
void KeReleaseSpinLock(int*, int) {}
#define RtlCopyMemory std::memcpy
#define RtlZeroMemory(dst, len) std::memset(dst, 0, len)
#include "Injection.h"

int main() {
    Injection mic;
    UCHAR input[1920], output[1920];
    std::memset(input, 1, sizeof input);
    assert(!mic.demand() && !mic.push(0, input));
    mic.state(&mic, true);
    auto first = mic.demand();
    assert(first && mic.push(first, input));
    mic.read(output, 480);
    assert(output[0] == 1 && output[479] == 1);
    mic.read(output, sizeof output);
    assert(output[1439] == 1 && !output[1440] && !output[1919]);
    for (int i = 1; i <= 6; ++i) {
        std::memset(input, i, sizeof input);
        assert(mic.push(first, input));
    }
    for (int i = 3; i <= 6; ++i) {
        mic.read(output, sizeof output);
        assert(output[0] == i && output[1919] == i);
    }
    assert(mic.push(first, input));
    mic.state(&mic, false);
    mic.state(&mic, true);
    assert(mic.demand() != first && !mic.push(first, input));
    mic.read(output, sizeof output);
    for (auto byte : output) assert(!byte);
}
