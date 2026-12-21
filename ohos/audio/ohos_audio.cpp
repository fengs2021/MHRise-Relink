// HarmonyOS port of nn::audio (runtime/src/nnsdk/audio.cpp) using OHAudio C API.
// Compile instead of audio.cpp when MHRISE_OHOS_AUDIO=1.
//
// Porting notes:
//  - AAudio's data callback is frame-based and returns CONTINUE; OHAudio's
//    write-data callback is byte-based and returns AUDIO_DATA_CALLBACK_RESULT_INVALID
//    when a full period is unavailable (Huawei guidance; avoids crackling).
//  - One process-wide renderer stays open; Wwise AudioOut open/close churn only
//    touches the queue (nnsdk::audio::ColaContinua), never the renderer.
//  - A monotonic fallback clock keeps releasing Wwise buffers when OHAudio
//    callbacks stall, identical to upstream AAudio behaviour.

#include "ohos_audio.h"

#if defined(MHRISE_OHOS_AUDIO)

#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>

#include <pthread.h>
#include <time.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>

#include "nnsdk/activity.h"
#include "nnsdk/audio_cola.h"
#include "nnsdk/os.h"
#include "nnsdk/types.h"
#include "nnsdk/nvn/flags.h"

namespace nn::os {
class SystemEvent;  // primer miembro: SystemEventType; misma dirección
}

namespace nn::audio {

namespace {
void preparar_salida();  // abre el renderer OHAudio en segundo plano
}

struct AudioDeviceName {
    char name[256];
};

int GetActiveAudioDeviceChannelCountForOutput() {
    preparar_salida();  // Wwise pregunta al arrancar, antes de abrir su AudioOut
    return 2;
}

Result GetActiveAudioDeviceName(AudioDeviceName* out) {
    strncpy(out->name, "AudioStereoJackOutput", sizeof out->name);
    return ResultSuccess;
}

// Igual que audio.cpp: un solo aviso inicial (AutoClear).
Result AcquireAudioDeviceNotificationForOutput(os::SystemEvent* event) {
    preparar_salida();
    static std::atomic<bool> notified{false};
    auto* e = reinterpret_cast<os::SystemEventType*>(event);
    const bool first = !notified.exchange(true);
    char name[16] = "?";
    pthread_getname_np(pthread_self(), name, sizeof name);
    printf("[audio] AcquireAudioDeviceNotificationForOutput %p en '%s': %s\n", static_cast<void*>(event), name,
           first ? "primera, con aviso" : "sin aviso");
    if (NVN_FLAG("audio_warning_v1")) {
        if (!first) return Result{1};
        nnsdk::signal_system_event(e);
        return ResultSuccess;
    }
    nnsdk::create_system_event(e, /*auto_clear=*/true, /*signaled=*/first);
    return ResultSuccess;
}

// --- AudioOut (Wwise sink) ---
struct AudioOutParameter {
    int32_t sample_rate;
    uint16_t channel_count;
    uint16_t reserved;
    uint32_t magic;
};
struct AudioOutBuffer {
    void* next;
    void* buffer;
    size_t buffer_size;
    size_t data_size;
    size_t reserved;
};
static_assert(sizeof(AudioOutBuffer) == 40, "layout de 40 bytes (5 campos de 8 bytes)");
struct AudioOut {
    uint32_t handle;
};

namespace {

constexpr int kStreamChannels = 2;
constexpr int32_t kSampleRate = 48000;
constexpr size_t kColaFrames = kSampleRate / 4;  // 250 ms: 4 buffers de ~21 ms
// OHAudio no expone frames-per-burst; fijamos el periodo del callback. 480 frames = 10 ms.
// TODO-1: ajustar a la ráfaga real de la ruta (Bluetooth/USB) tras medir en dispositivo.
constexpr int32_t kCallbackFrames = 480;

int64_t ahora_ns() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return int64_t(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
}

bool continuidad() { return !NVN_FLAG("audio_v1"); }

bool silencio(const void* datos, size_t bytes) {
    const auto* p = static_cast<const uint8_t*>(datos);
    for (size_t i = 0; i < bytes; i++)
        if (p[i]) return false;
    return true;
}

class HostAudioOut {
public:
    int channels = kStreamChannels;
    bool started = false;
    std::deque<AudioOutBuffer*> released;  // con el lock de SharedRenderer
};

class SharedRenderer;
std::atomic<SharedRenderer*> existing_renderer{nullptr};

class SharedRenderer {
public:
    static SharedRenderer& get() {
        static SharedRenderer s;
        return s;
    }

    void activity_changed(bool resumed) {
        std::lock_guard control(control_);
        {
            std::lock_guard lock(m_);
            paused_ = !resumed;
            last_callback_ns_ = 0;
            reloj_.ultimo_ns = ahora_ns();
            reloj_.resto = 0;
        }
        if (auto* r = renderer_.load(); r && resumed != requested_start_) {
            const OH_AudioStream_Result res = resumed ? OH_AudioRenderer_Start(r) : OH_AudioRenderer_Pause(r);
            if (res == AUDIOSTREAM_SUCCESS) {
                requested_start_ = resumed;
            } else {
                printf("[audio] OHOS activity transition: %d\n", int(res));
                dead_ = true;
            }
        }
    }

    void attach(HostAudioOut* out) {
        std::lock_guard lock(m_);
        active_ = out;
        starts_++;
    }
    void detach(HostAudioOut* out, bool closing) {
        const bool cont = continuidad();
        std::lock_guard lock(m_);
        if (active_ == out) active_ = nullptr;
        cola_.parar(out, cont, [](void* o, void* b) {
            static_cast<HostAudioOut*>(o)->released.push_back(static_cast<AudioOutBuffer*>(b));
        });
        (closing ? closes_ : stops_)++;
    }
    void opened() {
        std::lock_guard lock(m_);
        opens_++;
    }
    void append(HostAudioOut* out, AudioOutBuffer* b) {
        const size_t frames = b->data_size / (size_t(kStreamChannels) * sizeof(int16_t));
        const bool cebado = !out->started && silencio(b->buffer, b->data_size), cont = continuidad();
        std::lock_guard lock(m_);
        cola_.encolar(out, b, static_cast<const int16_t*>(b->buffer), frames, cebado, cont);
        liberar_locked();
        appended_++;
        if (cebado) cebados_++;
    }
    AudioOutBuffer* pop_released(HostAudioOut* out) {
        AudioOutBuffer* b = nullptr;
        char informe[640];
        informe[0] = 0;
        const bool cont = continuidad();
        {
            std::lock_guard lock(m_);
            const int64_t t = ahora_ns();
            if (!nnsdk::activity_state().running()) return nullptr;
            const int64_t last_cb = last_callback_ns_.load(std::memory_order_relaxed);
            if (size_t n = cont ? reloj_.frames(t, last_cb, kSampleRate) : 0) {
                reserva_frames_ += cola_.descartar(n);
                liberar_locked();
            }
            if (!out->released.empty()) {
                b = out->released.front();
                out->released.pop_front();
                released_++;
            }
            if (!next_report_ns_) next_report_ns_ = t + kInformeNs;
            if (t >= next_report_ns_) informe_locked(t, informe, sizeof informe);
        }
        if (informe[0] && NVN_FLAG("verbose_log")) fputs(informe, stdout);
        if (dead_.exchange(false)) std::thread([this] { reopen(); }).detach();
        return b;
    }

private:
    SharedRenderer() {
        existing_renderer.store(this);
        std::thread([this] { open(); }).detach();
    }

    void open() {
        OH_AudioStreamBuilder* b = nullptr;
        if (OH_AudioStreamBuilder_Create(&b, AUDIOSTREAM_TYPE_RENDERER) != AUDIOSTREAM_SUCCESS) return;
        OH_AudioStreamBuilder_SetSamplingRate(b, kSampleRate);
        OH_AudioStreamBuilder_SetChannelCount(b, kStreamChannels);
        OH_AudioStreamBuilder_SetSampleFormat(b, AUDIOSTREAM_SAMPLE_S16LE);
        OH_AudioStreamBuilder_SetEncodingType(b, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetLatencyMode(b, AUDIOSTREAM_LATENCY_MODE_FAST);
        OH_AudioStreamBuilder_SetRendererInfo(b, AUDIOSTREAM_USAGE_GAME);
        OH_AudioStreamBuilder_SetFrameSizeInCallback(b, kCallbackFrames);
        OH_AudioStreamBuilder_SetRendererWriteDataCallback(b, &SharedRenderer::callback, this);
        // TODO-2: SetRendererErrorCallback requiere API>=20. Con syscap 10-19 usar
        // OH_AudioStreamBuilder_SetRendererCallback (struct de callbacks deprecado).
        // OH_AudioStreamBuilder_SetRendererErrorCallback(b, &SharedRenderer::on_error, this);

        OH_AudioRenderer* r = nullptr;
        const int64_t t0 = ahora_ns();
        const OH_AudioStream_Result r0 = OH_AudioStreamBuilder_GenerateRenderer(b, &r);
        OH_AudioStreamBuilder_Destroy(b);
        if (r0 != AUDIOSTREAM_SUCCESS || !r) {
            printf("[audio] OHOS GenerateRenderer: %d (sigue el reloj de reserva, sin sonido)\n", int(r0));
            return;
        }
        std::lock_guard control(control_);
        requested_start_ = nnsdk::activity_state().foreground();
        if (requested_start_ && OH_AudioRenderer_Start(r) != AUDIOSTREAM_SUCCESS) dead_ = true;
        {
            std::lock_guard lock(m_);
            reloj_.umbral_ns = std::max<int64_t>(40000000LL,
                                                  3 * int64_t(kCallbackFrames) * 1000000000LL / kSampleRate);
        }
        // 测试用静音：mhr.ini 的 no_audio=1 时把本应用音频流音量置 0，
        // 只影响游戏自己的声音，不碰系统音量（有声书/来电不受影响）。
        if (NVN_FLAG("no_audio")) {
            OH_AudioRenderer_SetVolume(r, 0.0f);
            printf("[audio] no_audio: renderer volume = 0 (solo este proceso)\n");
        }
        int32_t frames_cb = 0;
        OH_AudioRenderer_GetFrameSizeInCallback(r, &frames_cb);
        printf("[audio] salida OHAudio %d Hz, %d canales, frame/callback %d frames (una para todo el proceso, "
               "abierta en %.1f ms; start %d)\n",
               kSampleRate, kStreamChannels, frames_cb, (ahora_ns() - t0) / 1e6, int(requested_start_));
        renderer_.store(r);
    }

    void reopen() {
        OH_AudioRenderer* r = nullptr;
        {
            std::lock_guard control(control_);
            std::lock_guard lock(m_);
            r = renderer_.exchange(nullptr);
        }
        if (r) {
            OH_AudioRenderer_Stop(r);
            OH_AudioRenderer_Release(r);
        }
        printf("[audio] OHAudio desconectado: se reabre\n");
        open();
    }

    static void on_error(OH_AudioRenderer*, void* user, OH_AudioStream_Result error) {
        auto* self = static_cast<SharedRenderer*>(user);
        self->last_error_ = int(error);
        self->dead_ = true;
    }

    // OHAudio write-data: `audioDataSize` está en BYTES; INVALID descarta el periodo.
    static OH_AudioData_Callback_Result callback(OH_AudioRenderer*, void* user, void* audio, int32_t audioDataSize);

    void liberar_locked() {
        cola_.liberar([](void* o, void* b) {
            static_cast<HostAudioOut*>(o)->released.push_back(static_cast<AudioOutBuffer*>(b));
        });
    }

    void informe_locked(int64_t t, char* out, size_t size) {
        const double s = (t - next_report_ns_ + kInformeNs) / 1e9;
        OH_AudioRenderer* st = renderer_.load();
        uint32_t underflows = 0;
        if (st) OH_AudioRenderer_GetUnderflowCount(st, &underflows);
        snprintf(out, size,
                 "[audio] %.1f s: %llu Open, %llu Start, %llu Stop, %llu Close; %llu buffers encolados (%llu de "
                 "cebado), %llu devueltos; en cola %.0f ms, reloj de reserva %.0f ms, perdidos %.0f ms; OHAudio "
                 "underflows %u%s\n",
                 s, ull(opens_), ull(starts_), ull(stops_), ull(closes_), ull(appended_), ull(cebados_),
                 ull(released_), cola_.en_cola() * 1000.0 / kSampleRate,
                 reserva_frames_ * 1000.0 / kSampleRate,
                 (cola_.perdidos() - perdidos_antes_) * 1000.0 / kSampleRate, underflows,
                 last_error_ ? ", hubo error" : "");
        next_report_ns_ = t + kInformeNs;
        opens_ = starts_ = stops_ = closes_ = appended_ = cebados_ = released_ = 0;
        reserva_frames_ = 0;
        perdidos_antes_ = cola_.perdidos();
    }
    static unsigned long long ull(uint64_t v) { return static_cast<unsigned long long>(v); }

    std::mutex control_;
    bool requested_start_ = false;
    std::atomic<OH_AudioRenderer*> renderer_{nullptr};
    std::atomic<bool> dead_{false};
    std::atomic<int> last_error_{0};
    std::atomic<int64_t> last_callback_ns_{0};
    std::mutex m_;
    bool paused_ = false;
    HostAudioOut* active_ = nullptr;
    nnsdk::audio::ColaContinua cola_{kColaFrames, kStreamChannels};
    nnsdk::audio::RelojDeReserva reloj_;
    int64_t next_report_ns_ = 0;
    uint64_t opens_ = 0, starts_ = 0, stops_ = 0, closes_ = 0, appended_ = 0, cebados_ = 0, released_ = 0;
    uint64_t reserva_frames_ = 0, perdidos_antes_ = 0;
    static constexpr int64_t kInformeNs = 5000000000LL;
};

OH_AudioData_Callback_Result SharedRenderer::callback(OH_AudioRenderer*, void* user, void* audio, int32_t bytes) {
    auto* self = static_cast<SharedRenderer*>(user);
    const size_t bytes_per_frame = size_t(kStreamChannels) * sizeof(int16_t);
    const size_t frames = size_t(bytes) / bytes_per_frame;
    std::lock_guard lock(self->m_);
    if (self->paused_ || !nnsdk::activity_state().foreground()) {
        memset(audio, 0, size_t(bytes));
        return AUDIO_DATA_CALLBACK_RESULT_VALID;
    }
    const int64_t t = ahora_ns();
    self->last_callback_ns_.store(t, std::memory_order_relaxed);
    // Política OHAudio: solo un periodo COMPLETO; si faltan frames, INVALID hace
    // que el sistema descarte el periodo sin crujido (ver SDL_ohosaudio.c de MHGU).
    if (self->cola_.en_cola() < frames) return AUDIO_DATA_CALLBACK_RESULT_INVALID;
    (void)self->cola_.leer(static_cast<int16_t*>(audio), frames);
    self->liberar_locked();
    // no_audio（夜间静音）：LiveFlag 每秒重读 mhr.ini，开了就把输出清零。
    if (NVN_FLAG("no_audio")) memset(audio, 0, size_t(bytes));
    return AUDIO_DATA_CALLBACK_RESULT_VALID;
}

void preparar_salida() { SharedRenderer::get(); }

}  // namespace

std::mutex g_outs_mutex;
std::unordered_map<const AudioOut*, std::unique_ptr<HostAudioOut>> g_outs;
uint32_t g_next_handle = 1;

HostAudioOut* host(const AudioOut* out) {
    std::lock_guard lock(g_outs_mutex);
    auto it = g_outs.find(out);
    return it == g_outs.end() ? nullptr : it->second.get();
}

void InitializeAudioOutParameter(AudioOutParameter* p) {
    preparar_salida();
    memset(p, 0, sizeof *p);
    p->sample_rate = kSampleRate;
    p->channel_count = kStreamChannels;
}

Result OpenDefaultAudioOut(AudioOut* out, const AudioOutParameter& p) {
    if (p.sample_rate && p.sample_rate != kSampleRate) printf("[audio] AudioOut pide %d Hz\n", p.sample_rate);
    auto h = std::make_unique<HostAudioOut>();
    h->channels = p.channel_count ? p.channel_count : kStreamChannels;
    if (h->channels != kStreamChannels) printf("[audio] AudioOut de %d canales: se toca como estéreo\n", h->channels);
    SharedRenderer::get().opened();
    std::lock_guard lock(g_outs_mutex);
    out->handle = g_next_handle++;
    g_outs[out] = std::move(h);
    return ResultSuccess;
}

int GetAudioOutChannelCount(const AudioOut* out) {
    HostAudioOut* h = host(out);
    return h ? h->channels : kStreamChannels;
}

void SetAudioOutBufferInfo(AudioOutBuffer* b, void* buffer, size_t buffer_size, size_t data_size) {
    b->next = nullptr;
    b->buffer = buffer;
    b->buffer_size = buffer_size;
    b->data_size = data_size;
}

void* GetAudioOutBufferDataPointer(const AudioOutBuffer* b) { return b->buffer; }

int GetAudioOutState(const AudioOut* out) {
    HostAudioOut* h = host(out);
    return h && h->started ? 0 : 1;
}

Result StartAudioOut(AudioOut* out) {
    if (HostAudioOut* h = host(out)) {
        h->started = true;
        SharedRenderer::get().attach(h);
    }
    return ResultSuccess;
}

void StopAudioOut(AudioOut* out) {
    if (HostAudioOut* h = host(out)) {
        h->started = false;
        SharedRenderer::get().detach(h, false);
    }
}

void CloseAudioOut(AudioOut* out) {
    std::unique_ptr<HostAudioOut> h;
    {
        std::lock_guard lock(g_outs_mutex);
        auto it = g_outs.find(out);
        if (it == g_outs.end()) return;
        h = std::move(it->second);
        g_outs.erase(it);
    }
    SharedRenderer::get().detach(h.get(), true);
}

bool AppendAudioOutBuffer(AudioOut* out, AudioOutBuffer* b) {
    HostAudioOut* h = host(out);
    if (!h) return false;
    SharedRenderer::get().append(h, b);
    return true;
}

AudioOutBuffer* GetReleasedAudioOutBuffer(AudioOut* out) {
    HostAudioOut* h = host(out);
    return h ? SharedRenderer::get().pop_released(h) : nullptr;
}

}  // namespace nn::audio

void nnsdk::update_audio_activity(bool resumed) {
    if (auto* s = nn::audio::existing_renderer.load()) s->activity_changed(resumed);
}

#endif  // MHRISE_OHOS_AUDIO
