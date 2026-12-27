#pragma once

#include <algorithm>
#include <cstdio>

namespace nvn::thermal_hud {

enum class Tone { text, dim, warning, critical };
enum class TemperatureSource { cpu_gpu, battery };

struct Reading {
    char text[40];
    Tone tone;
};

inline Reading format_temperature(int celsius, TemperatureSource source) {
    Reading reading{};
    const bool battery = source == TemperatureSource::battery;
    std::snprintf(reading.text, sizeof reading.text, battery ? "TEMP %d^C BATT" : "TEMP %d^C", celsius);
    reading.tone = battery ? celsius >= 46 ? Tone::critical : celsius >= 42 ? Tone::warning : Tone::text
                            : celsius >= 80 ? Tone::critical : celsius >= 70 ? Tone::warning : Tone::text;
    return reading;
}

inline Reading format(float headroom) {
    Reading reading{};
    if (!(headroom >= 0.0f)) {
        std::snprintf(reading.text, sizeof reading.text, "HEAT N/A");
        reading.tone = Tone::dim;
    } else {
        const int percent = static_cast<int>(std::clamp(headroom, 0.0f, 1.0f) * 100.0f + 0.5f);
        std::snprintf(reading.text, sizeof reading.text, "HEAT %d%%", percent);
        reading.tone = headroom >= 0.95f ? Tone::critical : headroom >= 0.8f ? Tone::warning : Tone::text;
    }
    return reading;
}

bool enabled();
Reading current();

}  // namespace nvn::thermal_hud
