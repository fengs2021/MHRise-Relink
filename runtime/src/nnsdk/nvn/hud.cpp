// HUD de rendimiento (ver hud.h). Todo en el hilo que presenta: sin locks.
// TODO(touch-merge): dropped from the touch patch (kept ours' OHOS behavior instead):
//   - mod import progress HUD (g_import / import_progress / importing_only_): ours removed
//     import_progress and no OHOS loader references nnsdk_import_progress, so both ends are gone;
//   - theirs' stats ring buffer, horizontal wrap layout and opacity fade (need cell_ /
//     horizontal_ / row_min_ / row_max_ members that ours' record()/draw_stats() don't have);
//   - theirs' gpu_busy retry throttle (gpu_retry_): ours' gpu_source_ state machine already
//     logs once and rescans at the 2 Hz sample rate.

#include "nnsdk/nvn/hud.h"

#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <thread>
#include <climits>
#include <ctime>

#include <atomic>
#include <bit>
#ifdef __ANDROID__
#include <sys/system_properties.h>
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <vector>

#include "nnsdk/host.h"
#include "nnsdk/nvn/commands.h"
#include "nnsdk/nvn/flags.h"
#include "nnsdk/nvn/nvn.h"
#include "nnsdk/runtime.h"
#include "nnsdk/ini.h"
#if __has_include("performance_hud/performance_hud.h")
#include "performance_hud/performance_hud.h"
#endif
#if __has_include("power_hud/power_hud.h")
#include "power_hud/power_hud.h"
#endif
#if __has_include("thermal_hud/thermal_hud.h")
#include "thermal_hud/thermal_hud.h"
#endif

#if __has_include("hud_shader_brief/visibility.h")
#include "hud_shader_brief/visibility.h"
#define NVN_HAS_SHADER_BRIEF 1
#endif


namespace nvn {
// The hottest CPU / GPU thermal zone in °C (as Peanuts Native's overlay and the GE3 / MHS2 ports read it), by a thread
// of its own every 2 s; INT_MIN where this phone doesn't let apps read any. And the battery's, the same way, for phones
// that hide the chip's zones. Below.
int soc_celsius();
int battery_celsius();
}  // namespace nvn
#include <jni.h>
static std::atomic<int> meter_temp{-999}, meter_mw{-1};
static std::atomic<long long> meter_stamp{0};
static long long meter_seconds(){
    return std::chrono::duration_cast<std::chrono::seconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
extern "C" JNIEXPORT void JNICALL Java_io_github_iamwilmar_mhriseport_LiveMeter_meter(JNIEnv*,jclass,jint temp,jint mw){
    meter_temp.store(temp);
    meter_mw.store(mw);
    meter_stamp.store(meter_seconds());
}
#include <mutex>
namespace nvn::hud {
struct Buffer {
    VkDevice device;
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    void* data = nullptr;
    VkDeviceSize size;
    ~Buffer() {
        if (data) vkUnmapMemory(device, memory);
        if (buffer) vkDestroyBuffer(device, buffer, nullptr);
        if (memory) vkFreeMemory(device, memory, nullptr);
    }
};
namespace {

uint32_t find_memory(uint32_t bits, VkMemoryPropertyFlags props) {
    const VkPhysicalDeviceMemoryProperties& m = vk()->memory;
    for (uint32_t k = 0; k < m.memoryTypeCount; k++)
        if ((bits & (1u << k)) && (m.memoryTypes[k].propertyFlags & props) == props) return k;
    return UINT32_MAX;
}

constexpr uint32_t kW = 44, kH = 26;       // en píxeles del swapchain (1920x1080): solo el número, que no estorbe
constexpr int32_t kX = 8, kY = 8;          // esquina superior izquierda
// The overlay with its other lines: a box at most this big (scale-2 text, 12 x 20 pixels a character and a line)
constexpr uint32_t kStatsW = 360, kStatsH = 190;
constexpr int kStatsLine = 20, kStatsPad = 8, kStatsLines = 9;
std::atomic<int> g_building{0};  // pipelines in the background threads (shader_queued / shader_done)
// El panel de ajustes (ver hud.h): un cajón que sale del borde derecho, de un tercio del ancho de la pantalla y toda su
// altura, con una fila por ajuste.
constexpr int64_t kPanelSlideNs = 180'000'000;    // lo que tarda en salir o esconderse
constexpr int64_t kPanelIdleNs = 8'000'000'000;   // sin tocarlo, se esconde solo
constexpr int kPanelHeader = 150, kPanelRow = 132;  // alto de la cabecera y de cada fila, en píxeles

// TODO(touch-merge): theirs also tracks mod-import progress here (g_import / g_import_lock /
// g_import_stage); skipped - ours has no import_progress producer nor importing_only_ consumer.
// Fuente de 5x7: cada fila, 5 bits (el alto a la izquierda).
struct Glyph {
    char c;
    uint8_t rows[7];
};
constexpr Glyph kFont[] = {
    {'0', {0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E}}, {'1', {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E}},
    {'2', {0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F}}, {'3', {0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E}},
    {'4', {0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02}}, {'5', {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E}},
    {'6', {0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E}}, {'7', {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08}},
    {'8', {0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E}}, {'9', {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C}},
    {'.', {0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C}}, {'%', {0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03}},
    {'F', {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10}}, {'P', {0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10}},
    {'S', {0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E}}, {'R', {0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11}},
    {'E', {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F}}, {'A', {0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11}},
    {'L', {0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F}}, {'G', {0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F}},
    {'M', {0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11}}, {'/', {0x01, 0x01, 0x02, 0x04, 0x08, 0x10, 0x10}},
    {'-', {0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00}}, {':', {0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00}},
    {'O', {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}}, {'N', {0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11}},
    {'B', {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E}}, {'C', {0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E}},
    {'D', {0x1E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1E}}, {'H', {0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11}},
    {'I', {0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E}}, {'J', {0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C}},
    {'K', {0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11}}, {'Q', {0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D}},
    {'T', {0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04}}, {'U', {0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}},
    {'V', {0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04}}, {'W', {0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A}},
    {'X', {0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11}}, {'Y', {0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04}},
    {'Z', {0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F}},
};

struct Rgba {
    uint8_t r, g, b, a;
};
constexpr Rgba kBack{12, 12, 14, 255};
constexpr Rgba kGood{80, 210, 110, 255}, kWarn{235, 195, 60, 255}, kBad{235, 80, 70, 255};
constexpr Rgba kEdge{58, 58, 66, 255}, kText{232, 232, 238, 255}, kOff{74, 74, 84, 255}, kKnob{240, 240, 244, 255};
constexpr Rgba kDim{150, 150, 160, 255}, kLine{34, 34, 40, 255};

// Los textos del panel, en español si el sistema está en español y en inglés si no.
// OHOS: no hay prop del sistema que leer aquí; ArkTS detecta el idioma del sistema (i18n) y
// escribe hud_language (es/en/zh) en mhr.ini; sin esa línea, inglés como el resto del port.
bool spanish() {
#ifdef __ANDROID__
    char value[PROP_VALUE_MAX] = "";
    if (__system_property_get("persist.sys.locale", value) <= 0) __system_property_get("ro.product.locale", value);
    return value[0] == 'e' && value[1] == 's';
#else
    static const int lang = [] {
        const char* v = getenv("NIER_LANG");
        return v && *v ? (v[0] == 'e' && v[1] == 's' ? 1 : 0) : 0;  // sin variable: inglés
    }();
    return lang == 1;
#endif
}

// El último toque de la pantalla, como lo deja el loader en NnsdkInput (host.h).
struct Touch {
    uint32_t serial = 0, state = 0;  // state: 1 posado, 0 levantado, 2 cancelado
    int sx = 0, sy = 0, x = 0, y = 0;  // dónde se posó y por dónde va (o dónde se levantó), en píxeles de la ventana
};
bool read_touch(Touch* t) {
    NnsdkInput* in = nnsdk::host().input;
    if (!in) return false;
    t->serial = in->touch_serial.load(std::memory_order_acquire);
    t->state = in->touch_state.load(std::memory_order_acquire);
    const uint64_t start = in->touch_start.load(std::memory_order_acquire), last = in->touch_last.load(std::memory_order_acquire);
    t->sx = static_cast<int32_t>(start & 0xffffffffu), t->sy = static_cast<int32_t>(start >> 32);
    t->x = static_cast<int32_t>(last & 0xffffffffu), t->y = static_cast<int32_t>(last >> 32);
    return t->serial == in->touch_serial.load(std::memory_order_acquire);  // si cambió a medias, al frame siguiente
}

class Hud {
    // Use the same live switches to decide whether to draw and which rows to rasterize.
    struct Metrics {
        bool frame_time = !NVN_FLAG("no_hud_frametime");
        bool cpu = !NVN_FLAG("no_hud_cpu");
        bool gpu = !NVN_FLAG("no_hud_gpu");
        bool ram = !NVN_FLAG("no_hud_ram");
        bool heat = false, power = false;
        int building = -1;
    };

public:
    uint64_t gpu_serial_ = 0;
    int64_t gpu_sum_ = 0, gpu_retry_ = 0;
    int gpu_samples_ = 0, real_count_ = 0, estimate_ = -1;
    double gpu_ms_ = 0;
    void real_frame(int64_t now) {
        int64_t ns = 0;
        ++real_count_;
        if (nvn::game_gpu_frame(gpu_serial_, ns) && ns > 0 && ns < 500000000) {
            gpu_sum_ += ns;
            ++gpu_samples_;
        } else ns=0;
        if (last_real_ && now > last_real_) {
            intervals_.push_back((now - last_real_) / 1e6);
            if (intervals_.size() > 300) intervals_.pop_front();
        }
        last_real_ = now;
        reals_.push_back(now);
        trim(reals_, now);
        trim(generated_, now);  // (with frame generation off none are added: the old ones go here)
    }
    void generated_frame() {
        generated_.push_back(last_real_);
        trim(generated_, last_real_);
    }
    void record(Uploads& uploads, VkCommandBuffer cmd, VkImage image, VkExtent2D extent, VkFormat format) {
        uploads.panel.reset();
        load_hud_cfg();
        // The counter goes off with no_fps in mhr.ini (live, as always) or from the panel, which writes that same line:
        // the choice also holds the next time the game opens.
        if (const bool file = NVN_FLAG("no_fps"); !flag_seen_ || file != flag_) flag_seen_ = true, flag_ = hidden_ = file;
        const int64_t now = std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
        gestures(extent, now);
        if (failed_) return;
        const bool bgra = format == VK_FORMAT_B8G8R8A8_UNORM || format == VK_FORMAT_B8G8R8A8_SRGB;
        if (!bgra && format != VK_FORMAT_R8G8B8A8_UNORM && format != VK_FORMAT_R8G8B8A8_SRGB) return;
        const int pending = std::max(g_building.load(std::memory_order_relaxed), 0);
        bool shaders = !NVN_FLAG("no_hud_shaders");
#ifdef NVN_HAS_SHADER_BRIEF
        shaders = shaders && shader_visibility_.visible(pending, now);
#endif
        Metrics metrics;
        if (shaders) metrics.building = pending;
#if __has_include("thermal_hud/thermal_hud.h")
        metrics.heat = thermal_hud::enabled();
#endif
#if __has_include("power_hud/power_hud.h")
        metrics.power = !NVN_FLAG("no_hud_power");
#endif
        if (metrics.frame_time || metrics.cpu || metrics.gpu || metrics.ram || metrics.heat || metrics.power || shaders) {
            sample(now, metrics.gpu);
            uint32_t bw = 0, bh = 0;
            draw_stats(bgra, &bw, &bh, metrics);
            int sw = 0, sh = 0;
            const uint32_t* src = scaled_rgba(pixels_, kStatsW, bw, bh, &sw, &sh);
            const int ox = kX + hud_x_, oy = kY + hud_y_;
            if (extent.width >= ox + sw && extent.height >= oy + sh && reserve(uploads.counter, sw, sh)) {
                VkBufferImageCopy region{};
                region.bufferRowLength = sw;
                region.bufferImageHeight = sh;
                region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
                region.imageOffset = {ox, oy, 0};
                region.imageExtent = {static_cast<uint32_t>(sw), static_cast<uint32_t>(sh), 1};
                record_counter(uploads, cmd, image, extent, format, region, true, bgra, src, sw);
            }
        } else if (!hidden_) {
            draw(bgra);
            int sw = 0, sh = 0;
            const uint32_t* src = scaled_rgba(pixels_, kW, kW, kH, &sw, &sh);
            const int ox = kX + hud_x_, oy = kY + hud_y_;
            if (extent.width >= ox + sw && extent.height >= oy + sh && reserve(uploads.counter, sw, sh)) {
                VkBufferImageCopy region{};
                region.bufferRowLength = sw;
                region.bufferImageHeight = sh;
                region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
                region.imageOffset = {ox, oy, 0};
                region.imageExtent = {static_cast<uint32_t>(sw), static_cast<uint32_t>(sh), 1};
                record_counter(uploads, cmd, image, extent, format, region, false, bgra, src, sw);
            }
        }
        record_panel(uploads, cmd, image, extent, bgra, now);
    }

private:
    // Horizontal layout scans the glyphs twice. Keep those reads off potentially uncached Vulkan upload memory.
    static_assert(kW * kH <= kStatsW * kStatsH);
    uint32_t pixels_[kStatsW * kStatsH]{};
    // Position/size of the overlay (mhr.ini: hud_x / hud_y in swapchain pixels on top of the 8,8 corner, hud_scale in
    // percent 50..200). Read once, so a change needs a restart; scaling is nearest-neighbour here into scaled_.
    int hud_x_ = 0, hud_y_ = 0, hud_scale_ = 100;
    bool hud_cfg_read_ = false;
    std::vector<uint32_t> scaled_;
    void load_hud_cfg() {
        if (hud_cfg_read_) return;
        hud_cfg_read_ = true;
        hud_x_ = static_cast<int>(nnsdk::ini::number("hud_x"));
        hud_y_ = static_cast<int>(nnsdk::ini::number("hud_y"));
        const int s = static_cast<int>(nnsdk::ini::number("hud_scale"));
        hud_scale_ = s <= 0 ? 100 : std::clamp(s, 50, 200);
    }
    // Native pixels (rowStride apart) scaled by hud_scale_ into scaled_ (contiguous, *sw wide). At 100% with a
    // matching stride it returns the source untouched.
    const uint32_t* scaled_rgba(const uint32_t* src, int rowStride, int bw, int bh, int* sw, int* sh) {
        if (hud_scale_ == 100 && rowStride == bw) { *sw = bw; *sh = bh; return src; }
        const int s = hud_scale_;
        const int w = std::max(1, (bw * s + 50) / 100), h = std::max(1, (bh * s + 50) / 100);
        scaled_.resize(size_t(w) * h);
        for (int y = 0; y < h; y++) {
            const int sy = std::min(bh - 1, y * 100 / s);
            const uint32_t* srow = src + size_t(sy) * rowStride;
            uint32_t* drow = scaled_.data() + size_t(y) * w;
            for (int x = 0; x < w; x++) drow[x] = srow[std::min(bw - 1, x * 100 / s)];
        }
        *sw = w; *sh = h; return scaled_.data();
    }
    void record_counter(Uploads& uploads, VkCommandBuffer cmd, VkImage image, VkExtent2D extent, VkFormat format,
                        VkBufferImageCopy region, bool stats, bool bgra, const uint32_t* src, uint32_t srcStride) {
        Buffer& b = *uploads.counter;
#if __has_include("performance_hud/performance_hud.h")
        if (performance_hud::record(uploads.performance, cmd, image, extent, format,
                const_cast<uint32_t*>(src), b.size, region, stats, bgra)) return;
#endif
        std::memcpy(b.data, src, sizeof(uint32_t) * size_t(srcStride) * region.imageExtent.height);
        overlay_copy(cmd, b, image, region);
    }
    static void overlay_copy(VkCommandBuffer cmd, const Buffer& b, VkImage image, const VkBufferImageCopy& region) {
        order_present_writes(cmd, image);
        vkCmdCopyBufferToImage(cmd, b.buffer, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
    }
    static void trim(std::deque<int64_t>& q, int64_t now) {
        while (!q.empty() && now - q.front() > 1000000000) q.pop_front();
    }
    // El panel: cuánto asoma (0 a 1) en este instante, según cuándo se abrió o se cerró.
    float panel_shown(int64_t now) const {
        const float t = std::clamp(static_cast<float>(now - panel_at_) / kPanelSlideNs, 0.0f, 1.0f);
        const float eased = 1.0f - (1.0f - t) * (1.0f - t);
        return panel_open_ ? panel_from_ + (1.0f - panel_from_) * eased : panel_from_ * (1.0f - eased);
    }
    void set_panel(bool open, int64_t now) {
        if (open == panel_open_) return;
        panel_from_ = panel_shown(now);  // desde donde esté: abrirlo a medio esconderse no da un salto
        panel_open_ = open;
        panel_at_ = now;
        touched_at_ = now;
        if (open) {  // por si los ficheros cambiaron desde fuera
            const bool marked = has_setup() && access(data_file("elegir_carpeta").c_str(), F_OK) == 0;
            if (marked != choose_folder_) choose_folder_ = marked, panel_dirty_ = true;
            const bool tv = has_tv() && nnsdk::ini::on("tv_mode");
            if (tv != tv_) tv_ = tv, panel_dirty_ = true;
            const bool fg = nnsdk::ini::on("lsfg");
            if (fg != fg_) fg_ = fg, panel_dirty_ = true;
        }
    }
    // Las filas del panel, en orden: el contador de FPS y la generación de frames siempre; el modo TV si el port lo tiene;
    // cambiar de carpeta si la app tiene pantalla de inicio.
    enum RowId { kRowFps, kRowFg, kRowTv, kRowFolder };
    static int rows(RowId* out) {
        int n = 0;
        out[n++] = kRowFps;
        out[n++] = kRowFg;
        if (has_tv()) out[n++] = kRowTv;
        if (has_setup()) out[n++] = kRowFolder;
        return n;
    }
    // ¿El port tiene modo TV (la consola en la base)? El loader pone NIER_TV_MODE en los que lo traen.
    static bool has_tv() {
        static const bool tv = getenv("NIER_TV_MODE") != nullptr;
        return tv;
    }
    // <datos>/<name>.
    static std::string data_file(const char* name) {
        const char* data = getenv("NIER_DATA");
        return std::string(data ? data : ".") + "/" + name;
    }
    // ¿La app tiene pantalla de inicio (la que pide la carpeta del juego)? El loader pone NIER_SETUP cuando la carpeta sale
    // de ella. Solo entonces tiene sentido la fila "Cambiar carpeta".
    static bool has_setup() {
        static const bool setup = getenv("NIER_SETUP") != nullptr;
        return setup;
    }
    // Los gestos, una vez por frame presentado.
    // Abrir: el gesto de "atrás" del sistema desde el borde derecho (el de la flecha; Android se queda con ese toque y al
    // juego solo le llega la tecla, que el loader convierte en NnsdkInput::hud_gesture), o un dedo que se posa en la mitad
    // derecha de la pantalla y va hacia la izquierda al menos un octavo de su ancho.
    // Con el panel fuera: un toque en una fila cambia su ajuste; un toque fuera del panel, deslizar hacia la derecha, el
    // mismo gesto del borde o un rato sin tocarlo lo esconden.
    void gestures(VkExtent2D extent, int64_t now) {
        const int w = static_cast<int>(extent.width);
        const int panel_w = w / 3;
        if (NnsdkInput* in = nnsdk::host().input) {
            const uint64_t gesture = in->hud_gesture.load(std::memory_order_acquire);
            if (!gesture_seen_) gesture_seen_ = true, gesture_ = gesture;  // lo de antes de empezar no cuenta
            if (gesture != gesture_) {
                gesture_ = gesture;
                // Si ese mismo toque ya lo abrió deslizando (el sistema tardó en quedárselo), no lo cierra.
                if (!(panel_open_ && opened_by_ == static_cast<uint32_t>(gesture >> 32))) set_panel(!panel_open_, now);
            }
        }
        Touch t;
        if (!read_touch(&t)) return;
        if (!touch_seen_) touch_seen_ = true, touch_handled_ = t.serial;
        if (t.serial != touch_handled_) {
            const int dx = t.x - t.sx, dy = t.y - t.sy;
            const bool ended = t.state != 1;
            if (t.state == 2) {
                touch_handled_ = t.serial;
            } else if (!panel_open_) {
                if (t.sx > w / 2 && dx < -w / 8 && std::abs(dy) * 2 < -dx) {
                    set_panel(true, now);
                    opened_by_ = t.serial;
                    touch_handled_ = t.serial;  // al levantar este mismo dedo no pasa nada más
                } else if (ended) {
                    touch_handled_ = t.serial;
                }
            } else if (dx > w / 12 && std::abs(dy) * 2 < dx) {
                set_panel(false, now);
                touch_handled_ = t.serial;
            } else if (ended) {
                if (std::abs(dx) < 32 && std::abs(dy) < 32) {
                    if (t.x < w - panel_w) {
                        set_panel(false, now);
                    } else {
                        touched_at_ = now;
                        const int row = t.y >= kPanelHeader ? (t.y - kPanelHeader) / kPanelRow : -1;
                        RowId ids[4];
                        if (row >= 0 && row < rows(ids)) {
                            if (ids[row] == kRowFps) set_hidden(!hidden_);
                            else if (ids[row] == kRowFg) set_fg(!fg_);
                            else if (ids[row] == kRowTv) set_tv(!tv_);
                            else set_choose_folder(!choose_folder_);
                        }
                    }
                }
                touch_handled_ = t.serial;
            }
        }
        if (panel_open_ && now - touched_at_ > kPanelIdleNs) set_panel(false, now);
    }
    void set_hidden(bool hidden) {
        hidden_ = hidden;
        panel_dirty_ = true;
        nnsdk::ini::set("no_fps", hidden ? "1" : "0");
        NVN_LOG("hud: contador de FPS %s desde el panel\n", hidden ? "apagado" : "encendido");
    }
    // "Cambiar carpeta": con el fichero <datos>/elegir_carpeta, la pantalla de inicio de la app (que normalmente arranca el
    // juego directamente) vuelve a salir la próxima vez que se abra, para elegir otra carpeta; ella misma borra el fichero.
    void set_choose_folder(bool on) {
        choose_folder_ = on;
        panel_dirty_ = true;
        const std::string file = data_file("elegir_carpeta");
        if (!on) {
            unlink(file.c_str());
        } else if (const int fd = open(file.c_str(), O_WRONLY | O_CREAT, 0644); fd >= 0) {
            close(fd);
        }
        NVN_LOG("hud: cambiar de carpeta al abrir la app: %s\n", on ? "sí" : "no");
    }
    // "Frame generation": the lsfg line of mhr.ini, which the presenter reads live (lsfg/framegen.cpp): on and off at
    // once, and kept for the next start
    void set_fg(bool on) {
        fg_ = on;
        panel_dirty_ = true;
        nnsdk::ini::set("lsfg", on ? "1" : "0");
        NVN_LOG("hud: frame generation %s from the panel\n", on ? "on" : "off");
    }
    // "TV mode": with tv_mode in mhr.ini the game thinks it's docked (more resolution, Pro Controller) from the next
    // time it opens; the mode is decided at start-up (nnsdk::tv_mode).
    void set_tv(bool on) {
        tv_ = on;
        panel_dirty_ = true;
        nnsdk::ini::set("tv_mode", on ? "1" : "0");
        NVN_LOG("hud: modo TV al abrir la app: %s\n", on ? "sí" : "no");
    }
    void record_panel(Uploads& uploads, VkCommandBuffer cmd, VkImage image, VkExtent2D extent, bool bgra, int64_t now) {
        const uint32_t w = extent.width / 3, h = extent.height;
        if (w < 360 || h < static_cast<uint32_t>(kPanelHeader + kPanelRow)) return;
        const uint32_t visible = static_cast<uint32_t>(panel_shown(now) * w + 0.5f);
        if (!visible) return;
        if (panel_w_ != w || panel_h_ != h || panel_bgra_ != bgra) panel_dirty_ = true;
        if (hidden_ != panel_drawn_hidden_) panel_dirty_ = true;  // lo apagaron con el fichero, desde fuera
        if (panel_dirty_) {
            // A submitted copy retains its immutable pixels until its own fence signals.
            if (panel_.use_count() > 1) panel_.reset();
            if (!reserve(panel_, w, h)) return;
            panel_w_ = w;
            panel_h_ = h;
            panel_bgra_ = bgra;
            panel_dirty_ = false;
            panel_drawn_hidden_ = hidden_;
            draw_panel(reinterpret_cast<Rgba*>(panel_->data), bgra);
        }
        // Asoma por el borde derecho: las `visible` primeras columnas del panel, pegadas al borde.
        VkBufferImageCopy region{};
        region.bufferRowLength = w;
        region.bufferImageHeight = h;
        region.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
        region.imageOffset = {static_cast<int32_t>(extent.width - visible), 0, 0};
        region.imageExtent = {visible, h, 1};
        uploads.panel = panel_;
        overlay_copy(cmd, *panel_, image, region);
    }
    // La cabecera y una fila por ajuste: su nombre y un interruptor (verde con el pomo a la derecha, encendido; gris con el
    // pomo a la izquierda, apagado).
    void draw_panel(Rgba* px, bool bgra) const {
        const int w = static_cast<int>(panel_w_), h = static_cast<int>(panel_h_);
        const auto put = [&](int x, int y, Rgba c) {
            if (x < 0 || y < 0 || x >= w || y >= h) return;
            px[y * w + x] = bgra ? Rgba{c.b, c.g, c.r, c.a} : c;
        };
        const auto rect = [&](int x0, int y0, int rw, int rh, Rgba c) {
            for (int y = y0; y < y0 + rh; y++)
                for (int x = x0; x < x0 + rw; x++) put(x, y, c);
        };
        const auto pill = [&](int x0, int y0, int pw, int ph, Rgba c) {  // rectángulo con los extremos redondos
            const int r = ph / 2;
            for (int y = 0; y < ph; y++)
                for (int x = 0; x < pw; x++) {
                    const int cx = x < r ? r : x >= pw - r ? pw - r - 1 : x, ex = x - cx, ey = y - r;
                    if (ex * ex + ey * ey <= r * r) put(x0 + x, y0 + y, c);
                }
        };
        const auto text = [&](int x, int y, int scale, const char* s, Rgba c) {
            for (; *s; s++, x += 6 * scale) {
                const Glyph* g = nullptr;
                for (const Glyph& f : kFont)
                    if (f.c == *s) g = &f;
                if (!g) continue;
                for (int r = 0; r < 7; r++)
                    for (int b = 0; b < 5; b++)
                        if (g->rows[r] & (0x10 >> b)) rect(x + b * scale, y + r * scale, scale, scale, c);
            }
        };
        const bool es = spanish();
        const int margin = 44;
        rect(0, 0, w, h, kBack);
        rect(0, 0, 4, h, kEdge);  // el canto que da al juego
        text(margin, (kPanelHeader - 7 * 6) / 2, 6, es ? "AJUSTES" : "SETTINGS", kText);
        rect(4, kPanelHeader - 3, w - 4, 3, kEdge);
        // Las filas de rows(): el contador de FPS, el modo TV y volver a elegir la carpeta del juego.
        struct Row {
            const char* es;
            const char* en;
            const char* hint_es;  // una línea pequeña debajo (o nullptr)
            const char* hint_en;
            bool on;
        };
        const Row all[] = {{"CONTADOR DE FPS", "FPS COUNTER", nullptr, nullptr, !hidden_},
                           {"GENERAR FRAMES", "FRAME GEN", "X2 A 60 FPS", "X2 TO 60 FPS", fg_},
                           {"MODO TV", "TV MODE", "AL ABRIR LA APP", "AT NEXT START", tv_},
                           {"CAMBIAR CARPETA", "CHANGE FOLDER", "AL ABRIR LA APP", "AT NEXT START", choose_folder_}};
        RowId ids[4];
        const int count = rows(ids);
        int y = kPanelHeader;
        for (int k = 0; k < count; k++) {
            const Row& row = all[ids[k]];
            const int sw = 132, sh = 60, sx = w - sw - margin, sy = y + (kPanelRow - sh) / 2;
            if (row.hint_es) {
                text(margin, y + 30, 4, es ? row.es : row.en, kText);
                text(margin, y + 30 + 7 * 4 + 14, 3, es ? row.hint_es : row.hint_en, kDim);
            } else {
                text(margin, y + (kPanelRow - 7 * 4) / 2, 4, es ? row.es : row.en, kText);
            }
            pill(sx, sy, sw, sh, row.on ? kGood : kOff);
            pill(row.on ? sx + sw - sh + 5 : sx + 5, sy + 5, sh - 10, sh - 10, kKnob);
            rect(margin, y + kPanelRow - 2, w - 2 * margin, 2, kLine);
            y += kPanelRow;
        }
        // Al pie, cómo se cierra.
        text(margin, h - 70, 3, es ? "TOCA FUERA PARA CERRAR" : "TAP OUTSIDE TO CLOSE", kDim);
    }
    bool reserve(std::shared_ptr<Buffer>& buffer, uint32_t width, uint32_t height) {
        const VkDeviceSize size = VkDeviceSize{width} * height * 4;
        if (buffer && buffer->size >= size) return true;
        VkContext* c = vk();
        auto next = std::make_shared<Buffer>();
        next->device = c->device;
        next->size = size;
        Buffer& b = *next;
        VkBufferCreateInfo bi{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        bi.size = size;
        bi.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
        VkMemoryRequirements req;
        VkMemoryAllocateInfo ai{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
        if (vkCreateBuffer(c->device, &bi, nullptr, &b.buffer) != VK_SUCCESS) return fail();
        vkGetBufferMemoryRequirements(c->device, b.buffer, &req);
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = find_memory(req.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        if (ai.memoryTypeIndex == UINT32_MAX || vkAllocateMemory(c->device, &ai, nullptr, &b.memory) != VK_SUCCESS ||
            vkBindBufferMemory(c->device, b.buffer, b.memory, 0) != VK_SUCCESS ||
            vkMapMemory(c->device, b.memory, 0, VK_WHOLE_SIZE, 0, &b.data) != VK_SUCCESS)
            return fail();
        buffer = std::move(next);
        return true;
    }
    bool fail() {
        NVN_LOG("hud: no se pudo crear su buffer; sin HUD\n");
        failed_ = true;
        return false;
    }

    // A small text file's first bytes (sysfs, /proc), or false if it can't be read from the app
    static bool read_file(const char* path, char* out, size_t size) {
        const int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return false;
        const ssize_t n = read(fd, out, size - 1);
        close(fd);
        if (n <= 0) return false;
        out[n] = 0;
        return true;
    }
    // The GPU's busy %, from wherever this phone's driver puts it: Adreno's two kgsl files, or the one many Mali and
    // PowerVR kernels have. -1 where none of them can be read (most phones keep them from apps on newer Android).
    int gpu_busy() {
        static const char* const kPaths[] = {"/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage",
                                             "/sys/class/kgsl/kgsl-3d0/gpubusy", "/sys/kernel/gpu/gpu_busy",
                                             "/sys/kernel/ged/hal/gpu_utilization",
                                             // touch patch: extra probe paths from theirs (Mali / MediaTek)
                                             "/sys/module/ged/parameters/gpu_loading",
                                             "/sys/class/misc/mali0/device/utilisation",
                                             "/sys/class/misc/mali0/device/utilization"};
        constexpr int kCount = sizeof kPaths / sizeof kPaths[0];
        char buf[64];
        bool readable = false;
        for (int k = gpu_source_ >= 0 ? gpu_source_ : 0; k < kCount; k++) {
            if (gpu_source_ == -1) break;
            if (!read_file(kPaths[k], buf, sizeof buf)) {
                if (gpu_source_ >= 0) return -1;  // (it was readable a moment ago: a hiccup)
                continue;
            }
            readable = true;
            int value = -1;
            if (k == 1) {  // "busy total": cycles in the last sample window
                unsigned long long busy = 0, total = 0;
                if (sscanf(buf, "%llu %llu", &busy, &total) == 2 && total)
                    value = static_cast<int>(100.0 * std::min(busy, total) / total);
            } else {
                sscanf(buf, "%d", &value);
            }
            if (value < 0) continue;
            if (gpu_source_ < 0) NVN_LOG("hud: GPU load from %s\n", kPaths[k]);
            gpu_source_ = k;
            return std::min(value, 100);
        }
        if (readable) return -1;  // An empty sample window can recover on the next tick.
        if (gpu_source_ == -2) NVN_LOG("hud: this phone doesn't let apps read the GPU load\n");
        gpu_source_ = -1;
        return -1;
    }
    void gpu_sample(int64_t elapsed) {
        estimate_=-1;
        if (elapsed>0 && elapsed<1500000000LL && gpu_samples_>=3 && gpu_samples_*2>=real_count_) {
            gpu_ms_=double(gpu_sum_)/gpu_samples_/1e6;
            estimate_=int(std::min(100.,gpu_ms_*1e8*real_count_/elapsed)+.5);
        }
        gpu_sum_=gpu_samples_=real_count_=0;
    }
    // Everything the lines show, twice a second (a few small reads: nothing next to a frame)
    void sample(int64_t now, bool show_gpu) {
        if (sampled_at_ && now - sampled_at_ < 500'000'000) return;
        char buf[512];
        int64_t ticks = -1;
        if (read_file("/proc/self/stat", buf, sizeof buf)) {
            // (after the name in brackets: state, then 10 fields, then utime and stime)
            if (const char* p = strrchr(buf, ')')) {
                unsigned long ut = 0, st = 0;
                if (sscanf(p + 1, " %*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu", &ut, &st) == 2) ticks = ut + st;
            }
        }
        static const double hz = sysconf(_SC_CLK_TCK), cores = sysconf(_SC_NPROCESSORS_CONF);
        cpu_ = -1;
        if (sampled_at_ && cpu_ticks_ >= 0 && ticks >= cpu_ticks_ && hz > 0 && cores > 0) {
            const double busy = static_cast<double>(ticks - cpu_ticks_) / hz, wall = (now - sampled_at_) / 1e9;
            cpu_ = static_cast<int>(std::min(100.0, 100.0 * busy / (wall * cores)) + 0.5);
        }
        cpu_ticks_ = ticks;
        gpu_sample(now-sampled_at_);
        sampled_at_ = now;
        gpu_ = show_gpu ? gpu_busy() : -1;
        ram_app_ = -1.0f;
        ram_total_ = 0.0f;
        if (read_file("/proc/self/statm", buf, sizeof buf)) {
            unsigned long size = 0, resident = 0;
            if (sscanf(buf, "%lu %lu", &size, &resident) == 2)
                ram_app_ = static_cast<float>(resident * static_cast<double>(getpagesize()) / 1000000000.0);
        }
        if (read_file("/proc/meminfo", buf, sizeof buf)) {
            unsigned long total = 0, available = 0;
            if (const char* t = strstr(buf, "MemTotal:")) sscanf(t + 9, "%lu", &total);
            const char* a = strstr(buf, "MemAvailable:");
            if (total && a && sscanf(a + 13, "%lu", &available) == 1) {
                ram_total_ = static_cast<float>(static_cast<double>(total) * 1024.0 / 1000000000.0);
                ram_used_ = static_cast<float>(static_cast<double>(total - std::min(total, available)) * 1024.0 / 1000000000.0);
            }
        }
        // The game's frames: their average length over the last half second or so, and the 1 % low (the fps of the
        // slowest 1 % of the last 300)
        if (!intervals_.empty()) {
            const size_t n = std::min<size_t>(intervals_.size(), 15);
            double sum = 0;
            for (size_t k = intervals_.size() - n; k < intervals_.size(); k++) sum += intervals_[k];
            frame_ms_ = static_cast<float>(sum / n);
            std::vector<double> sorted(intervals_.begin(), intervals_.end());
            const size_t at = sorted.size() - 1 - sorted.size() / 100;
            std::nth_element(sorted.begin(), sorted.begin() + at, sorted.end());
            low_fps_ = sorted[at] > 0 ? static_cast<float>(1000.0 / sorted[at]) : 0.0f;
        }
    }
    Rgba fps_color() const {
        const int target = generated_.empty() ? 30 : 60;
        return shown_ >= target - 1 ? kGood : shown_ >= target * 5 / 6 ? kWarn : kBad;
    }
    // The box: the FPS (in its colour) and each line that's on. bw, bh: the part of the buffer drawn.
    void draw_stats(bool bgra, uint32_t* bw, uint32_t* bh, const Metrics& metrics) {
        if (last_real_ - text_at_ > 250000000 || !text_at_) {
            text_at_ = last_real_;
            shown_ = static_cast<int>(reals_.size() + generated_.size());
        }
        struct Line {
            char text[40];
            Rgba color;
        };
        Line lines[kStatsLines + 2];  // touch patch: +2 rows for the power / temperature lines
        int n = 0;
        if (!hidden_) {
            if (generated_.empty()) snprintf(lines[n].text, sizeof lines[n].text, "%d FPS", std::min(shown_, 999));
            else snprintf(lines[n].text, sizeof lines[n].text, "%d FPS  %d REAL", std::min(shown_, 999),
                          static_cast<int>(reals_.size()));
            lines[n++].color = fps_color();
        }
        if (metrics.frame_time) {
            if (frame_ms_ > 0) snprintf(lines[n].text, sizeof lines[n].text, "%.1f MS  1%% LOW %.0f", frame_ms_, low_fps_);
            else snprintf(lines[n].text, sizeof lines[n].text, "N/A MS  1%% LOW N/A");
            lines[n++].color = frame_ms_ > 0 ? kText : kDim;
        }
        if (metrics.cpu) {
            if (cpu_ >= 0) snprintf(lines[n].text, sizeof lines[n].text, "CPU %d%%", cpu_);
            else snprintf(lines[n].text, sizeof lines[n].text, "CPU N/A");
            lines[n++].color = cpu_ >= 85 ? kWarn : cpu_ < 0 ? kDim : kText;
        }
        if (metrics.gpu) {
            if (gpu_ >= 0) snprintf(lines[n].text, sizeof lines[n].text, "GPU %d%%", gpu_);
            else if (estimate_>=0) snprintf(lines[n].text,sizeof lines[n].text,"GPU EST %d%% %.1fMS",estimate_,gpu_ms_);
            else snprintf(lines[n].text, sizeof lines[n].text, "GPU N/A");
            lines[n++].color = gpu_ >= 95 ? kWarn : gpu_ < 0 && estimate_ < 0 ? kDim : kText;
        }
        if (metrics.ram) {
            if (ram_app_ >= 0 && ram_total_ > 0)
                snprintf(lines[n].text, sizeof lines[n].text, "RAM %.1f GB  %.1f/%.1f", ram_app_, ram_used_, ram_total_);
            else if (ram_app_ >= 0) snprintf(lines[n].text, sizeof lines[n].text, "RAM %.1f GB  N/A", ram_app_);
            else if (ram_total_ > 0) snprintf(lines[n].text, sizeof lines[n].text, "RAM N/A  %.1f/%.1f", ram_used_, ram_total_);
            else snprintf(lines[n].text, sizeof lines[n].text, "RAM N/A");
            lines[n++].color = ram_total_ > 0 && ram_used_ > ram_total_ * 0.9f ? kWarn : kText;
        }
#if __has_include("thermal_hud/thermal_hud.h")
        if (metrics.heat) {
            const auto heat = thermal_hud::current();
            snprintf(lines[n].text, sizeof lines[n].text, "%s", heat.text);
            lines[n].color = heat.tone == thermal_hud::Tone::critical ? kBad :
                    heat.tone == thermal_hud::Tone::warning ? kWarn : heat.tone == thermal_hud::Tone::dim ? kDim : kText;
            ++n;
        }
#endif
#if !__has_include("thermal_hud/thermal_hud.h")
        // touch patch: chip / battery temperature (LiveMeter JNI + sysfs, from theirs), shown when
        // the optional thermal_hud module is absent (this build ships none).
        if (!NVN_FLAG("no_hud_heat")) {
            const int c = nvn::soc_celsius();
            if (c != INT_MIN) {
                snprintf(lines[n].text, sizeof lines[n].text, "SOC %d^C", c);
                lines[n++].color = c >= 80 ? kBad : c >= 70 ? kWarn : kText;
            }
            const bool fresh = meter_seconds() - meter_stamp.load() < 4;
            int b = fresh ? meter_temp.load() : -999;
            if (b == -999) {
                const int fallback = nvn::battery_celsius();
                if (fallback != INT_MIN) b = fallback * 10;
            }
            if (b != -999) {
                snprintf(lines[n].text, sizeof lines[n].text, "BATT %.1f^C", b / 10.0);
                lines[n++].color = b >= 460 ? kBad : b >= 420 ? kWarn : kText;
            } else if (c == INT_MIN) {
                snprintf(lines[n].text, sizeof lines[n].text, "TEMP N/A");
                lines[n++].color = kDim;
            }
        }
#endif
        if (const int building = metrics.building; building >= 0) {
            snprintf(lines[n].text, sizeof lines[n].text, "SHADERS %d", building);
            lines[n++].color = building > 0 ? kWarn : kDim;
        }
#if __has_include("power_hud/power_hud.h")
        if (metrics.power) {
            const int milliwatts = power_hud::milliwatts();
            // -2: charging (OHOS's battery-info API), the marker the no-module branch already used.
            if (milliwatts == power_hud::kUnavailable) snprintf(lines[n].text, sizeof lines[n].text, "PWR N/A");
            else if (milliwatts == -2) snprintf(lines[n].text, sizeof lines[n].text, "PWR PLUG");
            else snprintf(lines[n].text, sizeof lines[n].text, "PWR %.1f W", milliwatts / 1000.0f);
            lines[n++].color = milliwatts == power_hud::kUnavailable ? kDim : kText;
        }
#endif
#if !__has_include("power_hud/power_hud.h")
        // touch patch: estimated power draw (LiveMeter JNI, from theirs), shown when the optional
        // power_hud module is absent (this build ships none).
        if (!NVN_FLAG("no_hud_power")) {
            const bool fresh = meter_seconds() - meter_stamp.load() < 4;
            const int mw = fresh ? meter_mw.load() : -1;
            if (mw >= 0) snprintf(lines[n].text, sizeof lines[n].text, "EST %.1fW", mw / 1000.0);
            else snprintf(lines[n].text, sizeof lines[n].text, "%s", mw == -2 ? "PWR PLUG" : "PWR N/A");
            lines[n++].color = mw >= 0 ? kText : kDim;
        }
#endif
        // Debug → Detailed log or GPU breadcrumbs left on: the game runs at a third of its speed or less with either,
        // which looks like stutter and a low frame rate. Said here, so it isn't taken for the port being slow.
        if (n < kStatsLines && (NVN_FLAG("verbose_log") || NVN_FLAG("breadcrumbs") || NVN_FLAG("breadcrumbs_compute") ||
                                NVN_FLAG("breadcrumbs_light"))) {
            snprintf(lines[n].text, sizeof lines[n].text, "DEBUG ON  SLOW");
            lines[n++].color = kBad;
        }
        size_t longest = 0;
        for (int k = 0; k < n; k++) longest = std::max(longest, strlen(lines[k].text));
        const int w = std::min<int>(kStatsW, static_cast<int>(longest) * 12 - 2 + 2 * kStatsPad);
        const int h = std::min<int>(kStatsH, n * kStatsLine + 2 * kStatsPad - 6);
        const auto put = [&](int x, int y, Rgba c) {
            if (x < 0 || y < 0 || x >= w || y >= h) return;
            pixels_[y * static_cast<int>(kStatsW) + x] = std::bit_cast<uint32_t>(bgra ? Rgba{c.b, c.g, c.r, c.a} : c);
        };
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) put(x, y, kBack);
        for (int k = 0; k < n; k++) {
            int x = kStatsPad;
            const int y = kStatsPad + k * kStatsLine;
            for (const char* s = lines[k].text; *s; s++, x += 12) {
                const Glyph* g = nullptr;
                for (const Glyph& f : kFont)
                    if (f.c == *s) g = &f;
                if (!g) continue;  // (a space)
                for (int r = 0; r < 7; r++)
                    for (int b = 0; b < 5; b++)
                        if (g->rows[r] & (0x10 >> b))
                            for (int yy = 0; yy < 2; yy++)
                                for (int xx = 0; xx < 2; xx++) put(x + b * 2 + xx, y + r * 2 + yy, lines[k].color);
            }
        }
        *bw = static_cast<uint32_t>(w);
        *bh = static_cast<uint32_t>(h);
    }

    void draw(bool bgra) {
        const auto put = [&](int x, int y, Rgba c) {
            if (x < 0 || y < 0 || x >= static_cast<int>(kW) || y >= static_cast<int>(kH)) return;
            pixels_[y * kW + x] = std::bit_cast<uint32_t>(bgra ? Rgba{c.b, c.g, c.r, c.a} : c);
        };
        const auto rect = [&](int x0, int y0, int w, int h, Rgba c) {
            for (int y = y0; y < y0 + h; y++)
                for (int x = x0; x < x0 + w; x++) put(x, y, c);
        };
        const auto text = [&](int x, int y, int scale, const char* s, Rgba c) {
            for (; *s; s++, x += 6 * scale) {
                const Glyph* g = nullptr;
                for (const Glyph& f : kFont)
                    if (f.c == *s) g = &f;
                if (!g) continue;
                for (int r = 0; r < 7; r++)
                    for (int b = 0; b < 5; b++)
                        if (g->rows[r] & (0x10 >> b)) rect(x + b * scale, y + r * scale, scale, scale, c);
            }
        };
        rect(0, 0, kW, kH, kBack);

        // El número cambia cuatro veces por segundo, para que se pueda leer.
        if (last_real_ - text_at_ > 250000000 || !text_at_) {
            text_at_ = last_real_;
            shown_ = static_cast<int>(reals_.size() + generated_.size());
        }
        char line[8];
        snprintf(line, sizeof line, "%d", std::min(shown_, 999));
        const int scale = shown_ >= 100 ? 2 : 3;
        const int width = (static_cast<int>(strlen(line)) * 6 - 1) * scale;
        text((static_cast<int>(kW) - width) / 2, (static_cast<int>(kH) - 7 * scale + 1) / 2, scale, line, fps_color());
    }

    std::shared_ptr<Buffer> panel_;
    bool panel_bgra_ = false;
    // What the overlay's lines show, read twice a second (sample)
    int64_t sampled_at_ = 0;
    int64_t cpu_ticks_ = -1;  // the process's user + system time, in clock ticks, at sampled_at_
    int cpu_ = -1, gpu_ = -1, gpu_source_ = -2;  // % (-1: can't be read here); gpu_source_ -2: not looked yet
    float ram_app_ = 0.0f, ram_used_ = 0.0f, ram_total_ = 0.0f;  // GB
    float frame_ms_ = 0.0f, low_fps_ = 0.0f;
    bool failed_ = false;
    bool hidden_ = false, flag_ = false, flag_seen_ = false;  // the counter off; what no_fps said last
    bool panel_open_ = false, touch_seen_ = false, gesture_seen_ = false;
    bool panel_dirty_ = true, panel_drawn_hidden_ = false;  // hay que redibujarlo; el estado con el que se dibujó
    bool choose_folder_ = false;                   // la fila "Cambiar carpeta" (el fichero <datos>/elegir_carpeta)
    bool tv_ = false;                              // the "TV mode" row (tv_mode in mhr.ini)
    bool fg_ = nnsdk::ini::on("lsfg");             // the "Frame gen" row (lsfg in mhr.ini)
    uint32_t panel_w_ = 0, panel_h_ = 0;           // el tamaño con el que se crearon sus buffers
    float panel_from_ = 0.0f;                     // lo que asomaba cuando se abrió o se cerró por última vez
    int64_t panel_at_ = 0, touched_at_ = 0;       // cuándo fue eso, y la última vez que se tocó
    uint32_t touch_handled_ = 0;                  // el toque (NnsdkInput::touch_serial) ya atendido
    uint32_t opened_by_ = 0;                      // el toque que lo abrió deslizando
    uint64_t gesture_ = 0;                        // el último NnsdkInput::hud_gesture atendido
    std::deque<double> intervals_;          // ms entre frames reales (para el 1 % más lento, si vuelve a hacer falta)
    std::deque<int64_t> reals_, generated_;  // en el último segundo
    int64_t last_real_ = 0, text_at_ = 0;
#ifdef NVN_HAS_SHADER_BRIEF
    ShaderVisibility shader_visibility_;
#endif
    int shown_ = 0;
};

Hud g_hud;

}  // namespace

void real_frame(int64_t now_ns) { g_hud.real_frame(now_ns); }
void shader_queued() { g_building.fetch_add(1, std::memory_order_relaxed); }
void shader_done() { g_building.fetch_sub(1, std::memory_order_relaxed); }
void generated_frame() { g_hud.generated_frame(); }
void record(Uploads& uploads, VkCommandBuffer cmd, VkImage image, VkExtent2D extent, VkFormat format) {
    g_hud.record(uploads, cmd, image, extent, format);
}

}  // namespace nvn::hud
// ---- the overlay's TEMP line: /sys/class/thermal (the chip), /sys/class/power_supply (the battery) -----------------------
// touch patch: restored from theirs (git merge-file dropped it because ours rewrote the file tail).
// The zones whose type names a CPU or GPU sensor (Qualcomm cpu-1-0-usr / gpuss-0, MediaTek mtktscpu / soc_max / gpu,
// Exynos and Tensor BIG / MID / LITTLE / G3D; not the skin, battery, charger, modem or trip points, nor a zone turned
// off), found once; each read every 2 s and the hottest shown. A value over 1000 is millidegrees; 200 °C or more, or
// below -40, is no reading. (The GE3 port's code, after Peanuts Native's SocZones.)
namespace nvn {
namespace {
bool cpu_or_gpu_zone(std::string t) {
    for (char& ch : t) ch = static_cast<char>(tolower(static_cast<unsigned char>(ch)));
    for (const char* no : {"trip", "skin", "batt", "charg", "usb", "modem", "pa_", "pmic", "xo", "wifi", "camera", "flash"})
        if (t.find(no) != std::string::npos) return false;
    for (const char* yes : {"cpu", "gpu", "g3d", "soc", "big", "mid", "little", "tsens", "apc", "cluster"})
        if (t.find(yes) != std::string::npos) return true;
    return false;
}

std::string read_line(const char* path) {
    char buf[64] = {};
    FILE* f = fopen(path, "r");
    if (!f) return {};
    const size_t got = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    std::string t(buf, got);
    while (!t.empty() && (t.back() == '\n' || t.back() == ' ')) t.pop_back();
    return t;
}

int zone_celsius(const char* path) {
    const std::string t = read_line(path);
    if (t.empty()) return INT_MIN;
    char* end = nullptr;
    long v = strtol(t.c_str(), &end, 10);
    if (end == t.c_str()) return INT_MIN;
    if (v > 1000 || v < -1000) v /= 1000;
    return v < 200 && v > -40 ? static_cast<int>(v) : INT_MIN;
}

// The battery's temperature: tenths of a degree (/sys/class/power_supply/battery/temp, as Android's own BatteryManager
// reads it); readable on most phones where the thermal zones aren't
int battery_reading() {
    for (const char* path : {"/sys/class/power_supply/battery/temp", "/sys/class/power_supply/Battery/temp"}) {
        const std::string t = read_line(path);
        if (t.empty()) continue;
        char* end = nullptr;
        const long v = strtol(t.c_str(), &end, 10);
        if (end == t.c_str()) continue;
        const long c = v > 1000 ? v / 1000 : v / 10;  // (millidegrees on a few phones)
        if (c > -40 && c < 100) return static_cast<int>(c);
    }
    return INT_MIN;
}

std::atomic<int> g_celsius{INT_MIN}, g_battery{INT_MIN};

void start_thermal_reader() {
    static const bool started = [] {
        std::thread([] {
            pthread_setname_np(pthread_self(), "Thermal");
            std::vector<std::string> zones;
            std::string names;
            for (int i = 0; i < 200 && zones.size() < 64; i++) {
                char type_path[64], temp_path[64], mode_path[64];
                snprintf(type_path, sizeof type_path, "/sys/class/thermal/thermal_zone%d/type", i);
                snprintf(temp_path, sizeof temp_path, "/sys/class/thermal/thermal_zone%d/temp", i);
                snprintf(mode_path, sizeof mode_path, "/sys/class/thermal/thermal_zone%d/mode", i);
                const std::string t = read_line(type_path);
                if (t.empty()) {
                    if (access(temp_path, F_OK) != 0) break;  // (past the last zone)
                    continue;
                }
                if (read_line(mode_path).rfind("disabled", 0) == 0) continue;
                if (!cpu_or_gpu_zone(t) || zone_celsius(temp_path) == INT_MIN) continue;
                zones.push_back(temp_path);
                if (names.size() < 160) names += (names.empty() ? "" : ", ") + t;
            }
            if (zones.empty())
                NVN_LOG("hud: the phone doesn't let apps read the chip's temperature: %s\n",
                        battery_reading() != INT_MIN ? "the overlay shows the battery's" : "nor the battery's (thermal headroom)");
            else
                NVN_LOG("hud: chip temperature from %zu thermal zones (%s)\n", zones.size(), names.c_str());
            for (;;) {
                int hottest = INT_MIN;
                for (const std::string& z : zones) hottest = std::max(hottest, zone_celsius(z.c_str()));
                g_celsius.store(hottest, std::memory_order_relaxed);
                if (zones.empty()) g_battery.store(battery_reading(), std::memory_order_relaxed);
                timespec ts{2, 0};
                nanosleep(&ts, nullptr);
            }
        }).detach();
        return true;
    }();
    (void)started;
}
}  // namespace

int soc_celsius() {
    start_thermal_reader();
    return g_celsius.load(std::memory_order_relaxed);
}

int battery_celsius() {
    start_thermal_reader();
    return g_battery.load(std::memory_order_relaxed);
}
}  // namespace nvn
