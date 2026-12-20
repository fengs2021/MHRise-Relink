// Las primitivas de nn::os que el SDK implementa dentro de la memoria del propio objeto, sin tabla aparte: el
// juego las declara con inicializadores constexpr (todo a 0 ya es válido), las crea a millares y nunca las
// finaliza (SdkMutex no tiene Finalize). Se respeta el layout del SDK 11.4 y el estado vive en el objeto:
//   SdkMutexType           u32 cs                       (InternalCriticalSection)
//   SdkRecursiveMutexType  u32 cs; u32 count
//   LightEventType         u32 state; u8 auto_clear; u8 initialized; u32 (sin uso)
// Donde Horizon usa ArbitrateLock / WaitForAddress / SignalToAddress sobre esas palabras, aquí se usa futex.

#include <linux/futex.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include <pthread.h>

#include <atomic>
#include <cerrno>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

#include "nnsdk/nvn/flags.h"
#include "nnsdk/os.h"
#include "nnsdk/types.h"

namespace {

int futex_wait(uint32_t* word, uint32_t expected, const timespec* relative) {
    return syscall(SYS_futex, word, FUTEX_WAIT_PRIVATE, expected, relative, nullptr, 0) == 0 ? 0 : errno;
}
void futex_wake(uint32_t* word, int count) { syscall(SYS_futex, word, FUTEX_WAKE_PRIVATE, count, nullptr, nullptr, 0); }

uint32_t load(const uint32_t* word) { return __atomic_load_n(word, __ATOMIC_ACQUIRE); }
bool cas(uint32_t* word, uint32_t expected, uint32_t desired) {
    return __atomic_compare_exchange_n(word, &expected, desired, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

int64_t now_ns() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1'000'000'000LL + ts.tv_nsec;
}

[[noreturn]] void misuse(const char* what) {
    printf("[nnsdk] %s\n", what);
    fflush(stdout);
    abort();
}

// --- InternalCriticalSection ---
// Como en Horizon: 0 = libre; si no, el identificador del dueño (allí el handle del hilo, aquí su tid, que en
// Linux cabe de sobra en 30 bits) con el bit 30 puesto si puede haber alguien esperando.
constexpr uint32_t kWaiters = 0x40000000;

uint32_t self_tag() { return static_cast<uint32_t>(gettid()); }

bool cs_is_locked_by_current_thread(const uint32_t* cs) { return (load(cs) & ~kWaiters) == self_tag(); }

void cs_enter(uint32_t* cs) {
    const uint32_t me = self_tag();
    if (cas(cs, 0, me)) return;
    for (;;) {
        uint32_t v = load(cs);
        if (v == 0) {
            // Quien entra tras una espera deja el bit puesto: puede que quede otro esperando.
            if (cas(cs, 0, me | kWaiters)) return;
            continue;
        }
        if (!(v & kWaiters)) {
            if (!cas(cs, v, v | kWaiters)) continue;
            v |= kWaiters;
        }
        futex_wait(cs, v, nullptr);
    }
}

void cs_leave(uint32_t* cs) {
    if (__atomic_exchange_n(cs, 0, __ATOMIC_RELEASE) & kWaiters) futex_wake(cs, 1);
}

// --- LightEvent ---
// Estados del SDK: 0 sin señalar, 1 sin señalar con alguien esperando, 2 señalado. Señalar con esperas pendientes
// despierta a todos; en AutoClear se quedan la señal los que ganen el 2 -> 0 (uno) y los demás vuelven a dormir,
// que es lo que hace Horizon al despertar a uno solo. En ManualClear el que despierta vuelve aunque otro haya
// limpiado ya (un Signal + Clear seguido libera a los que esperaban, como en Horizon).
enum : uint32_t { kNotSignaled = 0, kWaiting = 1, kSignaled = 2 };

struct LightEvent {
    uint32_t state;
    uint8_t auto_clear;
    uint8_t initialized;
    uint32_t reserved;
};

// MONITOREO: histograma de esperas por objeto. Sirve para ver quién espera y quién
// señaliza, y detectar un evento señalizado sin esperador (signal perdido) o un
// esperador sin señal (deadlock). Solo activo con <datos>/verbose_log.
struct LightTrace {
    const void* obj;
    std::atomic<uint32_t> waits{0}, signals{0}, wakes{0}, timeouts{0};
    std::atomic<const void*> last_signal_pc{nullptr}, last_wait_pc{nullptr};
    std::atomic<int64_t> last_signal_ns{0}, last_wait_ns{0}, max_wait_ns{0};
    char waiter_name[24] = {};   // quién esperó (para emparejar con el que señaliza)
    char signal_name[24] = {};   // quién señalizó
    std::atomic<bool> zombie_reported{false};  // ya avisamos de que este iba a quedarse sin señal
};
constexpr int kLightTraces = 64;
LightTrace g_light_traces[kLightTraces];
std::atomic<uint32_t> g_light_trace_next{0};

LightTrace* trace_for(const void* obj) {
    for (int i = 0; i < kLightTraces; i++) {
        const void* cur = g_light_traces[i].obj;
        if (cur == obj) return &g_light_traces[i];
        if (!cur) {
            const void* expect = nullptr;
            if (__atomic_compare_exchange_n(&g_light_traces[i].obj, &expect, obj, false,
                                            __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
                return &g_light_traces[i];
            if (g_light_traces[i].obj == obj) return &g_light_traces[i];
        }
    }
    return nullptr;  // tabla llena: los objetos nuevos no se trazan
}

// Vuelca la tabla: se llama cuando una espera supera el umbral, así el volcado
// siempre está cerca del problema y no llena el log en régimen normal.
void dump_light_traces_impl(const char* why, const void* culprit) {
    static std::atomic<int> dumps{0};
    if (dumps++ > 60) return;
    char name[32] = "?";
    pthread_getname_np(pthread_self(), name, sizeof name);
    printf("[lev] ---- volcado (%s) desde '%s', culpable %p ----\n", why, name, culprit);
    // Primero los "zombis": alguien esperó y el evento no se señalizó nunca. Son los
    // que explican un cuelgue; el resto es ruido normal del juego.
    int zombies = 0;
    for (int i = 0; i < kLightTraces; i++) {
        LightTrace& t = g_light_traces[i];
        if (!t.obj || t.waits.load() == 0 || t.signals.load() != 0) continue;
        zombies++;
        printf("[lev] ZOMBI %p wait_by='%s' esperando desde hace %.1fms (w=%u s=0)\n", t.obj,
               t.waiter_name, (nnsdk::wait_clock_ns() - t.last_wait_ns.load()) / 1e6, t.waits.load());
    }
    if (zombies) printf("[lev] %d evento(s) sin señalizar\n", zombies);
    for (int i = 0; i < kLightTraces; i++) {
        LightTrace& t = g_light_traces[i];
        if (!t.obj) continue;
        printf("[lev] %p w=%u s=%u wake=%u to=%u maxw=%.1fms wait_by='%s' sig_by='%s' sig_pc=%p wait_pc=%p age=%.1fms\n",
               t.obj, t.waits.load(), t.signals.load(), t.wakes.load(), t.timeouts.load(),
               t.max_wait_ns.load() / 1e6,
               t.waiter_name, t.signal_name,
               t.last_signal_pc.load(), t.last_wait_pc.load(),
               (nnsdk::wait_clock_ns() - t.last_signal_ns.load()) / 1e6);
    }
}

thread_local int g_light_wake_err = -1;
thread_local uint32_t g_light_wake_state = 0;

// end: plazo absoluto en ns de CLOCK_MONOTONIC, o -1 sin plazo. false si venció.
bool light_wait(LightEvent* e, int64_t end) {
    for (;;) {
        uint32_t s = load(&e->state);
        if (s == kSignaled) {
            if (!e->auto_clear) return true;
            if (cas(&e->state, kSignaled, kNotSignaled)) return true;
            continue;
        }
        if (s == kNotSignaled && !cas(&e->state, kNotSignaled, kWaiting)) continue;
        timespec rel{}, *timeout = nullptr;
        if (end >= 0) {
            const int64_t left = end - now_ns();
            if (left <= 0) return false;
            rel = {static_cast<time_t>(left / 1'000'000'000), static_cast<long>(left % 1'000'000'000)};
            timeout = &rel;
        }
        const int err = futex_wait(&e->state, kWaiting, timeout);
        g_light_wake_err = err;  // DEPURACIÓN: por qué volvió la última espera (lo registra WaitLightEvent)
        g_light_wake_state = load(&e->state);
        if (err == 0 && !e->auto_clear) return true;  // despertado por un Signal
        if (err == ETIMEDOUT) return false;
    }
}

}  // namespace

namespace nn::os {

struct SdkMutexType {
    void Initialize();
    void Lock();
    void Unlock();
    uint32_t cs;
};

struct SdkRecursiveMutexType {
    void Initialize();
    void Lock();
    void Unlock();
    bool IsLockedByCurrentThread() const;
    uint32_t cs;
    uint32_t count;
};

struct LightEventType;

void SdkMutexType::Initialize() { __atomic_store_n(&cs, 0, __ATOMIC_RELEASE); }
void SdkMutexType::Lock() {
    if (cs_is_locked_by_current_thread(&cs)) misuse("SdkMutex::Lock: el hilo ya lo tiene (no es recursivo)");
    cs_enter(&cs);
}
void SdkMutexType::Unlock() {
    if (!cs_is_locked_by_current_thread(&cs)) misuse("SdkMutex::Unlock: el hilo no lo tiene");
    cs_leave(&cs);
}

void SdkRecursiveMutexType::Initialize() {
    __atomic_store_n(&cs, 0, __ATOMIC_RELEASE);
    count = 0;
}
void SdkRecursiveMutexType::Lock() {
    if (!cs_is_locked_by_current_thread(&cs)) cs_enter(&cs);
    count++;
}
void SdkRecursiveMutexType::Unlock() {
    if (!cs_is_locked_by_current_thread(&cs)) misuse("SdkRecursiveMutex::Unlock: el hilo no lo tiene");
    if (--count == 0) cs_leave(&cs);
}
bool SdkRecursiveMutexType::IsLockedByCurrentThread() const { return cs_is_locked_by_current_thread(&cs); }

void InitializeLightEvent(LightEventType* event, bool signaled, EventClearMode mode) {
    auto* e = reinterpret_cast<LightEvent*>(event);
    e->auto_clear = mode == EventClearMode_AutoClear;
    e->reserved = 0;
    e->initialized = 1;
    __atomic_store_n(&e->state, signaled ? kSignaled : kNotSignaled, __ATOMIC_RELEASE);
}
void FinalizeLightEvent(LightEventType* event) { reinterpret_cast<LightEvent*>(event)->initialized = 0; }

void SignalLightEvent(LightEventType* event) {
    nnsdk::log_signal("SignalLightEvent", event, __builtin_return_address(0));
    // MONITOREO: quién señaliza, cuándo y a qué estado. Un signal que llega cuando
    // nadie espera se ve aquí (w=0) y explica un wait posterior que nunca despierta.
    if (LightTrace* t = trace_for(event)) {
        // MONITOREO: el primer signal de un evento que ya tenía un esperador. Si el
        // juego se cuelga esperando algo, este es el punto donde se ve quién lo
        // desbloquea; y si nunca aparece, el culpable es quien debería haberlo hecho.
        if (NVN_FLAG("verbose_log") && t->signals.load() == 0 && t->waits.load() > 0) {
            char name[32] = "?";
            pthread_getname_np(pthread_self(), name, sizeof name);
            const void* ret = __builtin_return_address(0);
            printf("[lev] PRIMER-SIG %p por '%s' (esperaba '%s' desde hace %.1fms) ret=%p\n",
                   event, name, t->waiter_name,
                   (nnsdk::wait_clock_ns() - t->last_wait_ns.load()) / 1e6, ret);
        }
        t->signals.fetch_add(1, std::memory_order_relaxed);
        t->last_signal_pc.store(__builtin_return_address(0), std::memory_order_relaxed);
        t->last_signal_ns.store(nnsdk::wait_clock_ns(), std::memory_order_relaxed);
        pthread_getname_np(pthread_self(), t->signal_name, sizeof t->signal_name);
        if (NVN_FLAG("verbose_log")) {
            static std::atomic<int> logged{0};
            if (logged++ < 300) {
                char name[32] = "?";
                pthread_getname_np(pthread_self(), name, sizeof name);
                printf("[lev] SIG %p por '%s' (w=%u s=%u, antes estado=%u)\n", event, name,
                       t->waits.load(), t->signals.load(), load(&reinterpret_cast<LightEvent*>(event)->state));
            }
        }
    }
    auto* e = reinterpret_cast<LightEvent*>(event);
    if (__atomic_exchange_n(&e->state, kSignaled, __ATOMIC_ACQ_REL) == kWaiting) futex_wake(&e->state, INT_MAX);
}
void ClearLightEvent(LightEventType* event) { cas(&reinterpret_cast<LightEvent*>(event)->state, kSignaled, kNotSignaled); }
void WaitLightEvent(LightEventType* event) {
    LightTrace* ltrace = trace_for(event);
    const int64_t lstart = nnsdk::wait_clock_ns();
    if (ltrace) {
        ltrace->waits.fetch_add(1, std::memory_order_relaxed);
        ltrace->last_wait_pc.store(__builtin_return_address(0), std::memory_order_relaxed);
        ltrace->last_wait_ns.store(lstart, std::memory_order_relaxed);
        pthread_getname_np(pthread_self(), ltrace->waiter_name, sizeof ltrace->waiter_name);
    }
    const int64_t start = nnsdk::wait_clock_ns();
    g_light_wake_err = -1;
    light_wait(reinterpret_cast<LightEvent*>(event), -1);
    const int64_t waited = nnsdk::wait_clock_ns() - start;
    if (ltrace) {
        ltrace->wakes.fetch_add(1, std::memory_order_relaxed);
        int64_t prev = ltrace->max_wait_ns.load();
        while (waited > prev && !ltrace->max_wait_ns.compare_exchange_weak(prev, waited)) {}
    }
    auto* e = reinterpret_cast<LightEvent*>(event);
    if (waited > 150'000'000) {
        char what[96];
        snprintf(what, sizeof what, "WaitLightEvent[%s err %d estado %u]", e->auto_clear ? "auto" : "manual",
                 g_light_wake_err, g_light_wake_state);
        nnsdk::log_slow_wait(what, event, start, __builtin_return_address(0));
    }
}
bool TimedWaitLightEvent(LightEventType* event, TimeSpan timeout) {
    const int64_t now = now_ns();
    const int64_t end = timeout.ns >= INT64_MAX - now ? -1 : now + (timeout.ns > 0 ? timeout.ns : 0);
    const bool ok = light_wait(reinterpret_cast<LightEvent*>(event), end);
    if (!ok) nnsdk::log_slow_wait("TimedWaitLightEvent caducado", event, now, __builtin_return_address(0));
    return ok;
}

}  // namespace nn::os

// MONITOREO: volcado bajo demanda de la tabla de LightEvents (lo llama el watchdog
// del loader cada N segundos cuando <datos>/verbose_log existe). Sin esto, un
// bloqueo permanente solo se ve por el stack, sin saber qué evento falta.
extern "C" void nnsdk_dump_light_events(const char* why) { dump_light_traces_impl(why, nullptr); }

// DIAGNÓSTICO: señaliza a mano un LightEvent del juego (para comprobar si un cuelgue
// es sólo un signal que falta). No se usa en producción.
extern "C" void nnsdk_signal_light_event(void* event) {
    if (event) nn::os::SignalLightEvent(reinterpret_cast<nn::os::LightEventType*>(event));
}
