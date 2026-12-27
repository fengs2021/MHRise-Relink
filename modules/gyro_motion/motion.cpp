#include "gyro_motion/motion.h"
#include <chrono>
#include <mutex>

namespace {
std::mutex mutex;
rise_motion::Filter filter;
rise_motion::State state;
int64_t received = 0;
int64_t now() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
}

extern "C" void rise_motion_publish(const rise_motion::Packet* packet) {
    std::lock_guard lock(mutex);
    if (!packet) { filter.reset(); received = 0; return; }
    state = filter.sample(*packet);
    received = now();
}

extern "C" bool rise_motion_read(rise_motion::State* out) {
    std::lock_guard lock(mutex);
    if (!received || now() - received > 150'000'000) return false;
    *out = state;
    return true;
}
