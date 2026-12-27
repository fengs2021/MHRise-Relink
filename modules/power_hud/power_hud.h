#pragma once

#include <limits>

namespace power_hud {
inline constexpr int kUnavailable = std::numeric_limits<int>::min();
int milliwatts();
}
