// OHOS backend for Action Sound FX (modules/action_sound_fx/native).
//
// Same contract as its android_audio.cpp, which Android builds:
//   rise_sound::decode_android(path) -> interleaved float PCM, resampled by to_mix()
//   rise_sound::start_output() / close_output() / mix(out, frames)
//
// Decoding uses OH_AVSource + OH_AVDemuxer + OH_AVCodec (media NDK), output uses
// OHAudio, matching the rest of the OHOS port (ohos/audio/ohos_audio.cpp).
#include "action_sound_fx/native/audio.h"

#include <multimedia/player_framework/native_avcodec_audiocodec.h>
#include <multimedia/player_framework/native_avdemuxer.h>
#include <multimedia/player_framework/native_avsource.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>
#include <ohaudio/native_audiostream_base.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <fcntl.h>
#include <unistd.h>

namespace rise_sound {
namespace {

OH_AudioRenderer* renderer = nullptr;
std::atomic<bool> disconnected{false};

struct SourceDeleter {
  void operator()(OH_AVSource* s) const {
    if (s) OH_AVSource_Destroy(s);
  }
};
struct DemuxerDeleter {
  void operator()(OH_AVDemuxer* d) const {
    if (d) OH_AVDemuxer_Destroy(d);
  }
};
struct CodecDeleter {
  void operator()(OH_AVCodec* c) const {
    if (c) {
      OH_AudioCodec_Stop(c);
      OH_AudioCodec_Destroy(c);
    }
  }
};
using Source = std::unique_ptr<OH_AVSource, SourceDeleter>;
using Demuxer = std::unique_ptr<OH_AVDemuxer, DemuxerDeleter>;
using Codec = std::unique_ptr<OH_AVCodec, CodecDeleter>;

void on_error(OH_AVCodec*, int32_t code, void*) {
  fprintf(stderr, "[sound_fx] decoder error %d\n", code);
}

void on_stream_changed(OH_AVCodec*, OH_AVFormat*, void*) {}

void on_need_input(OH_AVCodec*, uint32_t index, OH_AVBuffer*, void* user) {
  auto* want = static_cast<int32_t*>(user);
  if (index != 0xFFFFFFFFu) *want = static_cast<int32_t>(index);
}

void on_output_ready(OH_AVCodec*, uint32_t index, OH_AVBuffer* buffer, void* user) {
  auto* state = static_cast<int32_t*>(user);
  (void)buffer;
  state[1] = index >= 0xFFFFFFFFu ? -1 : static_cast<int32_t>(index);
}

OH_AVCodecCallback callbacks() {
  OH_AVCodecCallback cb{};
  cb.onError = on_error;
  cb.onStreamChanged = on_stream_changed;
  cb.onNeedInputBuffer = on_need_input;
  cb.onNewOutputBuffer = on_output_ready;
  return cb;
}

// Decodes the first audio track to interleaved float samples.
Pcm decode_track(const std::filesystem::path& path) {
  const std::string file = path.string();
  const int fd = ::open(file.c_str(), O_RDONLY);
  if (fd < 0) throw std::runtime_error("Cannot open " + file);
  struct FdGuard {
    int fd;
    ~FdGuard() {
      if (fd >= 0) ::close(fd);
    }
  } guard{fd};

  off_t size = ::lseek(fd, 0, SEEK_END);
  if (size <= 0) throw std::runtime_error("Empty audio file");
  ::lseek(fd, 0, SEEK_SET);

  Source source(OH_AVSource_CreateWithFD(fd, 0, size));
  if (!source) throw std::runtime_error("Unsupported container: " + file);
  Demuxer demuxer(OH_AVDemuxer_CreateWithSource(source.get()));
  if (!demuxer) throw std::runtime_error("Cannot demux " + file);

  int32_t tracks = 0;
  OH_AVFormat* meta = OH_AVSource_GetSourceFormat(source.get());
  if (meta) {
    OH_AVFormat_GetIntValue(meta, OH_MD_KEY_TRACK_COUNT, &tracks);
    OH_AVFormat_Destroy(meta);
  }
  if (tracks <= 0) throw std::runtime_error("No tracks in " + file);

  int32_t chosen = -1;
  int32_t channels = 2, rate = kRate;
  OH_AVCodec* raw = nullptr;
  for (int32_t t = 0; t < tracks; ++t) {
    OH_AVFormat* format = OH_AVSource_GetTrackFormat(source.get(), t);
    if (!format) continue;
    const char* mime = nullptr;
    OH_AVFormat_GetStringValue(format, OH_MD_KEY_CODEC_MIME, &mime);
    const bool audio = mime && std::strncmp(mime, "audio/", 6) == 0;
    if (audio) {
      OH_AVFormat_GetIntValue(format, OH_MD_KEY_AUD_CHANNEL_COUNT, &channels);
      OH_AVFormat_GetIntValue(format, OH_MD_KEY_AUD_SAMPLE_RATE, &rate);
      raw = OH_AudioCodec_CreateByMime(mime, false);
      if (raw) {
        chosen = t;
        OH_AVFormat_Destroy(format);
        break;
      }
    }
    OH_AVFormat_Destroy(format);
  }
  if (chosen < 0 || !raw) throw std::runtime_error("No supported audio track in " + file);
  Codec codec(raw);

  if (OH_AVDemuxer_SelectTrackByID(demuxer.get(), chosen) != AV_ERR_OK)
    throw std::runtime_error("Cannot select audio track");
  OH_AVFormat* track_format = OH_AVSource_GetTrackFormat(source.get(), chosen);
  const OH_AVErrCode configured =
      track_format ? OH_AudioCodec_Configure(codec.get(), track_format) : AV_ERR_INVALID_VAL;
  if (track_format) OH_AVFormat_Destroy(track_format);
  if (configured != AV_ERR_OK ||
      OH_AudioCodec_Prepare(codec.get()) != AV_ERR_OK || OH_AudioCodec_Start(codec.get()) != AV_ERR_OK)
    throw std::runtime_error("Cannot start decoder for " + file);

  Pcm samples;
  samples.reserve(static_cast<size_t>(kRate) * size_t(channels) * 4);

  bool eof = false;
  using Clock = std::chrono::steady_clock;
  const auto deadline = Clock::now() + std::chrono::seconds(4);
  int32_t slots[2] = {0, -1};  // [0] input index wanted, [1] output index ready
  while (Clock::now() < deadline) {
    if (!eof) {
      OH_AVBuffer* in = OH_AudioCodec_GetInputBuffer(codec.get(), static_cast<uint32_t>(slots[0]));
      if (in != nullptr) {
        OH_AVCodecBufferAttr attr{};
        attr.offset = 0;
        attr.size = 0;
        attr.pts = 0;
        attr.flags = AVCODEC_BUFFER_FLAGS_NONE;
        OH_AVBuffer_SetBufferAttr(in, &attr);
        const OH_AVErrCode q = OH_AudioCodec_PushInputBuffer(codec.get(), static_cast<uint32_t>(slots[0]));
        if (q != AV_ERR_OK) {
          eof = true;
        } else {
          const int32_t before = slots[0];
          slots[0] = (before + 1) % 4;
        }
      }
    }
    if (slots[1] >= 0) {
      OH_AVBuffer* out = OH_AudioCodec_GetOutputBuffer(codec.get(), static_cast<uint32_t>(slots[1]));
      if (out != nullptr) {
        OH_AVCodecBufferAttr attr{};
        if (OH_AVBuffer_GetBufferAttr(out, &attr) == AV_ERR_OK) {
          if ((attr.flags & AVCODEC_BUFFER_FLAGS_EOS) != 0) {
            OH_AudioCodec_FreeOutputBuffer(codec.get(), static_cast<uint32_t>(slots[1]));
            slots[1] = -1;
            break;
          }
          const int32_t bytes = attr.size;
          if (bytes > 0) {
            uint8_t* data = OH_AVBuffer_GetAddr(out);
            if (data != nullptr) {
              // OHOS decoders hand back interleaved float PCM for these tracks; fall back to
              // 16-bit when the format says so.
              int32_t is_float = 1;
              OH_AVFormat* fmt = OH_AudioCodec_GetOutputDescription(codec.get());
              if (fmt) {
                OH_AVFormat_GetIntValue(fmt, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, &is_float);
                OH_AVFormat_Destroy(fmt);
              }
              if (is_float == 1) {
                const auto* f = reinterpret_cast<const float*>(data);
                samples.insert(samples.end(), f, f + bytes / static_cast<int32_t>(sizeof(float)));
              } else {
                const auto* s16 = reinterpret_cast<const int16_t*>(data);
                for (int32_t i = 0; i < bytes / static_cast<int32_t>(sizeof(int16_t)); ++i)
                  samples.push_back(static_cast<float>(s16[i]) / 32768.0f);
              }
            }
          }
        }
        OH_AudioCodec_FreeOutputBuffer(codec.get(), static_cast<uint32_t>(slots[1]));
      }
      slots[1] = -1;
    }
    if (eof && slots[1] < 0 && !samples.empty()) break;
    ::usleep(500);
  }

  if (samples.empty()) throw std::runtime_error("Decoded no samples from " + file);
  return to_mix(std::move(samples), channels, rate);
}

}  // namespace

Pcm decode_android(const std::filesystem::path& path) { return decode_track(path); }

namespace {
constexpr int32_t kFramesPerCallback = 512;

OH_AudioData_Callback_Result on_write(OH_AudioRenderer*, void* /*user*/, void* audioData,
                                     int32_t /*audioDataSize*/) {
  // OHAudio hands us one callback frame block of FLOAT32 stereo at kRate.
  mix(static_cast<float*>(audioData), kFramesPerCallback);
  return AUDIO_DATA_CALLBACK_RESULT_VALID;
}

void on_output_device_change(OH_AudioRenderer*, void*, OH_AudioStream_DeviceChangeReason) {
  disconnected.store(true);
}
}  // namespace

void close_output() {
  if (renderer != nullptr) {
    OH_AudioRenderer_Stop(renderer);
    OH_AudioRenderer_Release(renderer);
    renderer = nullptr;
  }
}

void start_output() {
  if (disconnected.exchange(false)) close_output();
  if (renderer != nullptr) return;

  OH_AudioStreamBuilder* builder = nullptr;
  if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_RENDERER) != AUDIOSTREAM_SUCCESS)
    throw std::runtime_error("No audio output");

  OH_AudioStreamBuilder_SetSamplingRate(builder, kRate);
  OH_AudioStreamBuilder_SetChannelCount(builder, 2);
  OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_F32LE);
  OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
  OH_AudioStreamBuilder_SetLatencyMode(builder, AUDIOSTREAM_LATENCY_MODE_FAST);
  OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_GAME);
  OH_AudioStreamBuilder_SetFrameSizeInCallback(builder, kFramesPerCallback);
  OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, on_write, nullptr);
  OH_AudioStreamBuilder_SetRendererOutputDeviceChangeCallback(builder, on_output_device_change, nullptr);

  const OH_AudioStream_Result created = OH_AudioStreamBuilder_GenerateRenderer(builder, &renderer);
  OH_AudioStreamBuilder_Destroy(builder);
  if (created != AUDIOSTREAM_SUCCESS || renderer == nullptr) {
    renderer = nullptr;
    throw std::runtime_error("Cannot create the audio renderer");
  }
  if (OH_AudioRenderer_Start(renderer) != AUDIOSTREAM_SUCCESS) {
    close_output();
    throw std::runtime_error("Cannot start the audio renderer");
  }
}

}  // namespace rise_sound
