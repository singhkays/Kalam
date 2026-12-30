#import "Services/ObjCExceptionCatcher.h"
#include <stdint.h>

// Swift Synchronization.Atomic requires macOS 15. Keep 14.6 render callbacks lock-free.
static inline uint64_t KalamAtomicLoad(const uint64_t *word) {
    return __atomic_load_n(word, __ATOMIC_ACQUIRE);
}
static inline void KalamAtomicStore(uint64_t *word, uint64_t value) {
    __atomic_store_n(word, value, __ATOMIC_RELEASE);
}
static inline bool KalamAtomicCAS(uint64_t *word, uint64_t oldValue, uint64_t newValue) {
    return __atomic_compare_exchange_n(word, &oldValue, newValue, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}
