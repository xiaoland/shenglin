#pragma once

// One WaveRT capture pin per endpoint. A generation identifies a continuous
// recording interval so delayed packets cannot cross a stop/start boundary.
class Injection {
    KSPIN_LOCK lock;
    void *owner = nullptr;
    ULONG epoch = 0;
    ULONG head = 0, count = 0;
    UCHAR bytes[4 * 1920] = {};
public:
    Injection() { KeInitializeSpinLock(&lock); }

    void state(void *stream, bool running) {
        KIRQL irql;
        KeAcquireSpinLock(&lock, &irql);
        if ((running && !owner) || (!running && owner == stream)) {
            owner = running ? stream : nullptr;
            if (++epoch == 0) ++epoch;
            head = count = 0;
            RtlZeroMemory(bytes, sizeof(bytes));
        }
        KeReleaseSpinLock(&lock, irql);
    }

    ULONG demand() {
        KIRQL irql;
        KeAcquireSpinLock(&lock, &irql);
        ULONG result = owner ? epoch : 0;
        KeReleaseSpinLock(&lock, irql);
        return result;
    }

    bool push(ULONG generation, const UCHAR *data) {
        KIRQL irql;
        KeAcquireSpinLock(&lock, &irql);
        bool accept = owner && generation == epoch;
        if (accept) {
            constexpr ULONG size = 1920;
            ULONG tail = (head + count) % sizeof(bytes);
            ULONG first = min(size, ULONG(sizeof(bytes) - tail));
            RtlCopyMemory(bytes + tail, data, first);
            RtlCopyMemory(bytes, data + first, size - first);
            count += size;
            if (count > sizeof(bytes)) {
                head = (tail + size) % sizeof(bytes);
                count = sizeof(bytes);
            }
        }
        KeReleaseSpinLock(&lock, irql);
        return accept;
    }

    void read(UCHAR *dst, ULONG length) {
        KIRQL irql;
        KeAcquireSpinLock(&lock, &irql);
        ULONG take = min(length, count);
        ULONG first = min(take, ULONG(sizeof(bytes) - head));
        RtlCopyMemory(dst, bytes + head, first);
        RtlCopyMemory(dst + first, bytes, take - first);
        head = (head + take) % sizeof(bytes);
        count -= take;
        KeReleaseSpinLock(&lock, irql);
        RtlZeroMemory(dst + take, length - take);
    }
};
