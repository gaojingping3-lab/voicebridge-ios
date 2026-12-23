#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdatomic.h>

// Lock-free single-producer single-consumer Int16 ring buffer (zero malloc on real-time audio thread)
typedef struct {
    int16_t *samples;
    size_t capacity; // in samples
    atomic_size_t readIdx;
    atomic_size_t writeIdx;
} VBRingBuffer;

static inline void VBRingBufferInit(VBRingBuffer *rb, int16_t *storage, size_t capacity) {
    rb->samples = storage;
    rb->capacity = capacity;
    atomic_init(&rb->readIdx, 0);
    atomic_init(&rb->writeIdx, 0);
}

static inline void VBRingBufferClear(VBRingBuffer *rb) {
    atomic_store_explicit(&rb->readIdx, 0, memory_order_release);
    atomic_store_explicit(&rb->writeIdx, 0, memory_order_release);
}

static inline size_t VBRingBufferAvailable(const VBRingBuffer *rb) {
    size_t w = atomic_load_explicit(&rb->writeIdx, memory_order_acquire);
    size_t r = atomic_load_explicit(&rb->readIdx, memory_order_acquire);
    if (w >= r) return w - r;
    return rb->capacity - r + w;
}

static inline size_t VBRingBufferWrite(VBRingBuffer *rb, const int16_t *src, size_t count) {
    if (!rb->samples || rb->capacity < 2 || count == 0) return 0;
    size_t w = atomic_load_explicit(&rb->writeIdx, memory_order_relaxed);
    size_t r = atomic_load_explicit(&rb->readIdx, memory_order_acquire);
    size_t freeSpace = (w >= r) ? (rb->capacity - w + r - 1) : (r - w - 1);
    if (count > freeSpace) count = freeSpace;
    size_t first = rb->capacity - w;
    if (first > count) first = count;
    memcpy(rb->samples + w, src, first * sizeof(int16_t));
    if (count > first) {
        memcpy(rb->samples, src + first, (count - first) * sizeof(int16_t));
    }
    size_t nextW = w + count;
    if (nextW >= rb->capacity) nextW -= rb->capacity;
    atomic_store_explicit(&rb->writeIdx, nextW, memory_order_release);
    return count;
}

static inline size_t VBRingBufferRead(VBRingBuffer *rb, int16_t *dst, size_t count) {
    if (!rb->samples || rb->capacity < 2 || count == 0) return 0;
    size_t r = atomic_load_explicit(&rb->readIdx, memory_order_relaxed);
    size_t w = atomic_load_explicit(&rb->writeIdx, memory_order_acquire);
    size_t avail = (w >= r) ? (w - r) : (rb->capacity - r + w);
    if (count > avail) count = avail;
    size_t first = rb->capacity - r;
    if (first > count) first = count;
    memcpy(dst, rb->samples + r, first * sizeof(int16_t));
    if (count > first) {
        memcpy(dst + first, rb->samples, (count - first) * sizeof(int16_t));
    }
    size_t nextR = r + count;
    if (nextR >= rb->capacity) nextR -= rb->capacity;
    atomic_store_explicit(&rb->readIdx, nextR, memory_order_release);
    return count;
}
