#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace rise_motion {
struct Packet {
    int64_t timestamp;
    float acceleration[3];
    float gyro[3];
    int rotation, sensitivity, deadzone, smoothing;
    bool ignore_shock, invert_yaw, invert_pitch;
};

struct State {
    float acceleration[3]{0, 0, -1};
    float angular_velocity[3]{};
    float angle[3]{};
    float direction[9]{1, 0, 0, 0, 1, 0, 0, 0, 1};
};

// Android sensors use the device's natural orientation, even in landscape.
inline void rotate(float* v, int rotation) {
    const float x = v[0], y = v[1];
    if (rotation == 1) { v[0] = y; v[1] = -x; }
    else if (rotation == 2) { v[0] = -x; v[1] = -y; }
    else if (rotation == 3) { v[0] = -y; v[1] = x; }
}

class Filter {
    int64_t previous_ = 0, muted_until_ = 0;
    float velocity_[3]{};
    float quaternion_[4]{0, 0, 0, 1};
    State state_{};
public:
    void reset() { *this = Filter{}; }

    State sample(const Packet& p) {
        if (p.timestamp <= 0) return state_;
        for (int i = 0; i < 3; ++i)
            if (!std::isfinite(p.acceleration[i]) || !std::isfinite(p.gyro[i])) return state_;
        if (previous_ && (p.timestamp <= previous_ || p.timestamp - previous_ > 250'000'000)) reset();
        const float dt = previous_ ? std::clamp(float(p.timestamp - previous_) * 1e-9f, 0.001f, 0.05f) : 0.01f;
        previous_ = p.timestamp;
        float acceleration[3], gyro[3];
        for (int i = 0; i < 3; ++i) {
            acceleration[i] = std::clamp(p.acceleration[i], -200.f, 200.f);
            gyro[i] = std::clamp(p.gyro[i], -100.f, 100.f);
        }
        rotate(acceleration, p.rotation);
        rotate(gyro, p.rotation);
        const float magnitude = std::sqrt(acceleration[0] * acceleration[0] + acceleration[1] * acceleration[1]
                                        + acceleration[2] * acceleration[2]);
        if (p.ignore_shock && std::abs(magnitude - 9.80665f) > 3.0f) muted_until_ = p.timestamp + 120'000'000;
        const float alpha = std::pow(std::clamp(p.smoothing, 0, 90) * 0.01f, dt / 0.01f);
        const float threshold = std::clamp(p.deadzone, 0, 100) * 0.001f;
        constexpr float tau = 6.283185307179586f;
        for (int i = 0; i < 3; ++i) {
            state_.acceleration[i] = -acceleration[i] / 9.80665f;
            float target = std::abs(gyro[i]) <= threshold || p.timestamp < muted_until_ ? 0.0f : gyro[i];
            target *= std::clamp(p.sensitivity, 25, 300) * 0.01f;
            if ((i == 0 && p.invert_pitch) || (i == 1 && p.invert_yaw)) target = -target;
            velocity_[i] = alpha * velocity_[i] + (1 - alpha) * target;
            if (p.timestamp < muted_until_) velocity_[i] = 0;
            state_.angular_velocity[i] = velocity_[i] / tau;
            state_.angle[i] += state_.angular_velocity[i] * dt;
        }
        const float x = quaternion_[0], y = quaternion_[1], z = quaternion_[2], w = quaternion_[3];
        const float rx = velocity_[0] * dt * .5f, ry = velocity_[1] * dt * .5f, rz = velocity_[2] * dt * .5f;
        quaternion_[0] += w * rx + y * rz - z * ry;
        quaternion_[1] += w * ry + z * rx - x * rz;
        quaternion_[2] += w * rz + x * ry - y * rx;
        quaternion_[3] -= x * rx + y * ry + z * rz;
        float norm = 0;
        for (float q : quaternion_) norm += q * q;
        norm = std::sqrt(norm);
        for (float& q : quaternion_) q /= norm;
        const float a = quaternion_[0], b = quaternion_[1], c = quaternion_[2], d = quaternion_[3];
        const float direction[9]{1-2*(b*b+c*c), 2*(a*b+c*d), 2*(a*c-b*d),
                                 2*(a*b-c*d), 1-2*(a*a+c*c), 2*(b*c+a*d),
                                 2*(a*c+b*d), 2*(b*c-a*d), 1-2*(a*a+b*b)};
        std::copy(direction, direction + 9, state_.direction);
        return state_;
    }
};
} // namespace rise_motion

extern "C" void rise_motion_publish(const rise_motion::Packet* packet);
extern "C" bool rise_motion_read(rise_motion::State* out);
