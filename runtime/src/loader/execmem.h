#pragma once
// HarmonyOS LSM gates mprotect(PROT_EXEC): without enclosing prctl(0x6a6974, 0, 0/1)
// (PR_SET_JITFORT) it returns EINVAL on worker threads. Verified on device
// (SGT-AL10 / HarmonyOS 7.0.0.130): prctl(0,0)=0 + mprotect RX = OK.
#include <sys/mman.h>
#include <sys/prctl.h>

#if defined(MHRISE_OHOS) || defined(__OHOS__)
namespace execmem {
inline int mprotect_exec(void* addr, size_t len, int prot) {
    if (prot & PROT_EXEC) prctl(0x6a6974, 0, 0);
    int r = mprotect(addr, len, prot);
    if (prot & PROT_EXEC) prctl(0x6a6974, 0, 1);
    return r;
}
}  // namespace execmem
#define MHRISE_MPROTECT(addr, len, prot) execmem::mprotect_exec((addr), (len), (prot))
#else
#define MHRISE_MPROTECT(addr, len, prot) mprotect((addr), (len), (prot))
#endif
