// See motion.h. OHOS: the shell's ArkTS sensor listener publishes packets through
// rise_motion_publish (modules/gyro_motion/motion.cpp), which we read here.
#include "nnsdk/motion.h"

#include "nnsdk/motion_filter.h"

#include <chrono>
#include <mutex>

#include "gyro_motion/motion.h"

namespace nnsdk::motion {

bool read(Reading* out, int64_t* delta_time_ns) {
    rise_motion::State st;
    if (!rise_motion_read(&st)) return false;
    for (int i = 0; i < 3; i++) {
        out->acceleration[i] = st.acceleration[i];
        out->angular_velocity[i] = st.angular_velocity[i];
        out->angle[i] = st.angle[i];
    }
    for (int i = 0; i < 9; i++) out->direction[i] = st.direction[i];
    *delta_time_ns = 5'000'000;
    return true;
}

}  // namespace nnsdk::motion
