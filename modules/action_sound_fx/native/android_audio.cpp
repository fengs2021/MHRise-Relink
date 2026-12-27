// Android backend for Action Sound FX. See THIRD_PARTY_NOTICES.md.
#include "audio.h"
#include <aaudio/AAudio.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <memory>
#include <unistd.h>

namespace rise_sound {
namespace {
AAudioStream *stream = nullptr;
std::atomic<bool> disconnected{false};

using Format = std::unique_ptr<AMediaFormat, decltype(&AMediaFormat_delete)>;
using Codec = std::unique_ptr<AMediaCodec, decltype(&AMediaCodec_delete)>;
using Extractor = std::unique_ptr<AMediaExtractor, decltype(&AMediaExtractor_delete)>;

Pcm decode_track(AMediaExtractor *ex, AMediaCodec *codec, AMediaFormat *format) {
  int32_t channels = 0, rate = 0, encoding = 2;
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &channels);
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, &rate);
  Pcm samples;
  bool eof = false;
  // Decoding runs synchronously on the first play. Bound a stalled or broken codec.
  using Clock = std::chrono::steady_clock;
  const auto deadline = Clock::now() + std::chrono::seconds(2);
  while (Clock::now() < deadline) {
    if (!eof) {
      auto i = AMediaCodec_dequeueInputBuffer(codec, 1000);
      if (i >= 0) {
        size_t cap = 0;
        auto *buf = AMediaCodec_getInputBuffer(codec, i, &cap);
        auto size = AMediaExtractor_getSampleSize(ex);
        eof = size < 0;
        if (!eof && (!buf || size_t(size) > cap || AMediaExtractor_readSampleData(ex, buf, cap) != size))
          throw std::runtime_error("Invalid audio input buffer");
        if (AMediaCodec_queueInputBuffer(codec, i, 0, eof ? 0 : size, eof ? 0 : AMediaExtractor_getSampleTime(ex),
                                         eof ? AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM : 0) != AMEDIA_OK)
          throw std::runtime_error("Audio decoder rejected input");
        if (!eof) AMediaExtractor_advance(ex);
      } else if (i != AMEDIACODEC_INFO_TRY_AGAIN_LATER) {
        throw std::runtime_error("Audio decoder input failed");
      }
    }
    AMediaCodecBufferInfo info{};
    auto o = AMediaCodec_dequeueOutputBuffer(codec, &info, 1000);
    if (o == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
      Format f(AMediaCodec_getOutputFormat(codec), AMediaFormat_delete);
      if (!f || !AMediaFormat_getInt32(f.get(), AMEDIAFORMAT_KEY_CHANNEL_COUNT, &channels) ||
          !AMediaFormat_getInt32(f.get(), AMEDIAFORMAT_KEY_SAMPLE_RATE, &rate))
        throw std::runtime_error("Missing audio format");
      AMediaFormat_getInt32(f.get(), "pcm-encoding", &encoding);
      if (encoding != 2 && encoding != 4) throw std::runtime_error("Unsupported PCM encoding");
      continue;
    }
    if (o == AMEDIACODEC_INFO_TRY_AGAIN_LATER || o == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) continue;
    if (o < 0 || info.size < 0) throw std::runtime_error("Audio decoder output failed");
    if (info.size > 0) {
      size_t cap = 0;
      auto *buf = AMediaCodec_getOutputBuffer(codec, o, &cap);
      const size_t width = encoding == 4 ? 4 : 2;
      const size_t count = info.size / width;
      if (!buf || info.offset < 0 || size_t(info.offset) > cap || size_t(info.size) > cap - info.offset ||
          info.size % width || count > kMaxSamples - samples.size())
        throw std::runtime_error("Invalid or oversized audio output");
      auto *p = buf + info.offset;
      const size_t at = samples.size();
      samples.resize(at + count);
      if (encoding == 4) memcpy(samples.data() + at, p, info.size);
      else for (size_t i = 0; i < count; ++i) samples[at + i] = int16_t(le16(p + i * 2)) / 32768.0f;
    }
    AMediaCodec_releaseOutputBuffer(codec, o, false);
    if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM)
      return to_mix(std::move(samples), channels, rate);
  }
  throw std::runtime_error("Audio decoder timed out");
}
} // namespace

Pcm decode_android(const std::filesystem::path &path) {
  std::unique_ptr<FILE, decltype(&fclose)> file(fopen(path.c_str(), "rb"), fclose);
  Extractor ex(AMediaExtractor_new(), AMediaExtractor_delete);
  if (!file || !ex || AMediaExtractor_setDataSourceFd(ex.get(), fileno(file.get()), 0,
          std::filesystem::file_size(path)) != AMEDIA_OK)
    throw std::runtime_error("Cannot open audio file");
  const auto tracks = AMediaExtractor_getTrackCount(ex.get());
  for (size_t t = 0; t < tracks; ++t) {
    Format f(AMediaExtractor_getTrackFormat(ex.get(), t), AMediaFormat_delete);
    const char *mime = nullptr;
    if (!f || !AMediaFormat_getString(f.get(), AMEDIAFORMAT_KEY_MIME, &mime) || !mime || strncmp(mime, "audio/", 6))
      continue;
    Codec codec(AMediaCodec_createDecoderByType(mime), AMediaCodec_delete);
    if (!codec || AMediaCodec_configure(codec.get(), f.get(), nullptr, nullptr, 0) != AMEDIA_OK ||
        AMediaCodec_start(codec.get()) != AMEDIA_OK) continue;
    if (AMediaExtractor_selectTrack(ex.get(), t) != AMEDIA_OK) throw std::runtime_error("Cannot select audio track");
    return decode_track(ex.get(), codec.get(), f.get());
  }
  throw std::runtime_error("No supported audio track");
}

void close_output() {
  if (stream) AAudioStream_close(stream);
  stream = nullptr;
}

void start_output() {
  if (disconnected.exchange(false)) close_output();
  if (stream) return;
  AAudioStreamBuilder *builder = nullptr;
  if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK) throw std::runtime_error("No audio output");
  AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
  AAudioStreamBuilder_setChannelCount(builder, 2);
  AAudioStreamBuilder_setSampleRate(builder, kRate);
  AAudioStreamBuilder_setPerformanceMode(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
  AAudioStreamBuilder_setUsage(builder, AAUDIO_USAGE_GAME);
  AAudioStreamBuilder_setDataCallback(builder, [](AAudioStream *, void *, void *out, int32_t frames) -> aaudio_data_callback_result_t {
    mix(static_cast<float *>(out), frames);
    return AAUDIO_CALLBACK_RESULT_CONTINUE;
  }, nullptr);
  AAudioStreamBuilder_setErrorCallback(builder, [](AAudioStream *, void *, aaudio_result_t) {
    disconnected = true;
  }, nullptr);
  auto result = AAudioStreamBuilder_openStream(builder, &stream);
  AAudioStreamBuilder_delete(builder);
  if (result == AAUDIO_OK) result = AAudioStream_requestStart(stream);
  if (result != AAUDIO_OK) {
    close_output();
    throw std::runtime_error(AAudio_convertResultToText(result));
  }
}
} // namespace rise_sound
