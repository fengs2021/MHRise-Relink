#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <stdexcept>
#include <vector>

namespace rise_sound {
using Pcm = std::vector<float>;
constexpr int kRate = 48000;
constexpr size_t kMaxSamples = (32u << 20) / sizeof(float);

// Stream control is serialized outside the AAudio callback.
Pcm decode_android(const std::filesystem::path &path);
void start_output();
void close_output();
void mix(float *out, int32_t frames);

inline uint16_t le16(const uint8_t *p) { return uint16_t(p[0] | p[1] << 8); }
inline uint32_t le32(const uint8_t *p) { return le16(p) | uint32_t(le16(p + 2)) << 16; }

// Resample short effects and voices to stereo. Bound both the source and destination.
inline Pcm to_mix(Pcm in, int channels, int rate) {
  if (channels < 1 || channels > 32 || rate < 1 || in.empty() || in.size() > kMaxSamples || in.size() % channels)
    throw std::runtime_error("Invalid audio data");
  for (auto &sample : in)
    if (!std::isfinite(sample)) sample = 0;
  if (channels == 2 && rate == kRate) return in;
  const size_t frames = in.size() / channels;
  const size_t n = uint64_t(frames) * kRate / rate;
  if (!n || n > kMaxSamples / 2) throw std::runtime_error("Invalid sound duration");
  Pcm out(n * 2);
  const double step = double(rate) / kRate;
  for (size_t i = 0; i < n; ++i) {
    const double pos = i * step;
    const size_t a = size_t(pos), b = std::min(a + 1, frames - 1);
    const float t = float(pos - a);
    for (int c = 0; c < 2; ++c) {
      const int src = channels == 1 ? 0 : c;
      out[i * 2 + c] = in[a * channels + src] * (1 - t) + in[b * channels + src] * t;
    }
  }
  return out;
}

// Empty means an encoding the platform decoder may understand.
inline Pcm read_wav(const std::vector<uint8_t> &d) {
  if (d.size() < 12 || memcmp(d.data(), "RIFF", 4) || memcmp(d.data() + 8, "WAVE", 4)) return {};
  int format = 0, channels = 0, rate = 0, bits = 0;
  const uint8_t *data = nullptr;
  size_t size = 0;
  for (size_t p = 12; p + 8 <= d.size();) {
    const size_t length = le32(d.data() + p + 4);
    if (length > d.size() - p - 8) throw std::runtime_error("Truncated WAV chunk");
    const uint8_t *body = d.data() + p + 8;
    if (!memcmp(d.data() + p, "fmt ", 4) && length >= 16) {
      format = le16(body);
      channels = le16(body + 2);
      rate = int(le32(body + 4));
      bits = le16(body + 14);
      if (format == 0xFFFE && length >= 40) format = le16(body + 24);
    } else if (!memcmp(d.data() + p, "data", 4)) {
      data = body;
      size = length;
    }
    p += 8 + length + (length & 1);
  }
  if (!data || !size || channels < 1 || rate < 1) throw std::runtime_error("Invalid WAV file");
  if (!(format == 1 && (bits == 8 || bits == 16 || bits == 24 || bits == 32)) &&
      !(format == 3 && (bits == 32 || bits == 64))) return {};
  const size_t bytes = bits / 8;
  if (size % bytes || size / bytes > kMaxSamples) throw std::runtime_error("Invalid WAV size");
  Pcm samples(size / bytes);
  for (auto &sample : samples) {
    if (format == 3 && bytes == 4) memcpy(&sample, data, 4);
    else if (format == 3) {
      double value;
      memcpy(&value, data, 8);
      sample = float(value);
    } else if (bytes == 1) sample = (data[0] - 128) / 128.0f;
    else if (bytes == 2) sample = int16_t(le16(data)) / 32768.0f;
    else if (bytes == 3) sample = int32_t(uint32_t(le16(data)) << 8 | uint32_t(data[2]) << 24) / 2147483648.0f;
    else sample = int32_t(le32(data)) / 2147483648.0f;
    data += bytes;
  }
  return to_mix(std::move(samples), channels, rate);
}
} // namespace rise_sound
