#include "loader/run.h"
#include "loader/game_window.h"

#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include <string>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>

#include "loader/crash.h"
#include "loader/imports.h"
#include "loader/nso.h"
#include "loader/probe.h"
#include "loader/tls.h"
#if defined(MHRISE_SPIN_WAIT_MODULE)
#include "spin_wait/spin.h"
#endif
#include "nnsdk/host.h"
#include "nnsdk/game_profile.h"
#include "nnsdk/rutas.h"

// Después de nso.h: <link.h> define STB_WEAK y STT_OBJECT como macros.
#include <link.h>

namespace {

Module g_main, g_sdk;
std::atomic<bool> g_done{false};

[[noreturn]] void die(const std::string& msg) {
    fprintf(stdout, "error: %s\n", msg.c_str());
    fflush(stdout);
    exit(1);
}

// MainThreadStackSize del main.npdm (META, offset 0x1C).
uint32_t npdm_stack_size(const std::string& path) {
    std::ifstream f(path, std::ios::binary);
    char buf[0x20] = {};
    if (!f.read(buf, sizeof buf) || memcmp(buf, "META", 4) != 0) return 0;
    uint32_t v;
    memcpy(&v, buf + 0x1C, sizeof v);
    return v;
}

template <typename Fn>
Fn game_fn(const Module& m, const char* name) {
    const ElfSym* s = m.find_export(name);
    return s ? reinterpret_cast<Fn>(m.addr(s->value)) : nullptr;
}

// MONITOREO: vuelca via.Application a <datos>/modules.txt. Los offsets salen del
// desensamblado del planificador real (main+0x6b0fbd4): el objeto Application está
// en [main+0x12a033f0] y su tabla de módulos en +0x348f0 (puntero) y +0x348f4
// (cuenta), con entradas de 0xd0 bytes.
bool dump_application_entries(const Module& m, const char* data_dir) {
    const std::string path = std::string(data_dir) + "/modules.txt";
    FILE* f = fopen(path.c_str(), "w");
    if (!f) {
        printf("[mod] no se pudo escribir %s\n", path.c_str());
        return false;
    }
    const uintptr_t app_ptr_off = 0x12a033f0;
    if (app_ptr_off + 8 > m.size) {
        fprintf(f, "# offset fuera de main\n");
        fclose(f);
        return false;
    }
    // El planificador llega al objeto por [x0+0x348f0] con x0 = *[0x12a033f0]; si esa
    // primera lectura no da un puntero válido se prueban las variantes habituales
    // (doble desreferencia y la dirección literal).
    uintptr_t app = *reinterpret_cast<const uintptr_t*>(m.addr(app_ptr_off));
    if (app < 0x1000 || app > 0x7fffffffffffULL)
        app = 0;
    if (!app) {
        // variante: el objeto ES la dirección literal 0x12a033f0 + base
        const uintptr_t lit = m.addr(app_ptr_off);
        const uint32_t c = *reinterpret_cast<const uint32_t*>(lit + 0x348f4);
        const uintptr_t a = *reinterpret_cast<const uintptr_t*>(lit + 0x348f0);
        fprintf(f, "# variante literal: count=%u arr=%p\n", c, reinterpret_cast<const void*>(a));
        if (c > 0 && c < 4096 && a > 0x1000) app = lit;
    }
    fprintf(f, "# base=%p app_ptr@0x%lx -> app=%p\n", reinterpret_cast<const void*>(m.base),
            static_cast<unsigned long>(app_ptr_off), reinterpret_cast<const void*>(app));
    if (!app) {
        fprintf(f, "# app nulo: mirando variantes\n");
        // probar a leer los campos directamente sobre la dirección de la variable
        const uintptr_t alt = m.addr(app_ptr_off);
        const auto* w = reinterpret_cast<const uint32_t*>(m.addr(0x12a033f0 - 0x348f0));
        fprintf(f, "# [0x12a033f0-0x348f0] = %p\n", reinterpret_cast<const void*>(w));
        fclose(f);
        printf("[mod] app nulo, ver modules.txt\n");
        return false;
    }
    const uintptr_t cnt_addr = app + 0x348f4, arr_addr = app + 0x348f0;
    const uint32_t count = *reinterpret_cast<const uint32_t*>(cnt_addr);
    const uintptr_t arr = *reinterpret_cast<const uintptr_t*>(arr_addr);
    fprintf(f, "# count@+0x348f4=%u  arr@+0x348f0=%p\n", count, reinterpret_cast<const void*>(arr));
    int written = 0;
    const uintptr_t ro = m.addr(m.seg_off[1]), ro_end = ro + m.seg_size[1];
    for (size_t i = 0; i < 269 && i < count + 8; ++i) {
        const uintptr_t row = arr + 0xd0 * i;
        const uintptr_t str = *reinterpret_cast<const uintptr_t*>(row);
        const auto* slot = reinterpret_cast<void* const*>(row - 16);
        const void* entry = *slot;
        if (str < ro || str >= ro_end) continue;
        fprintf(f, "%zu\t%p\t%.120s\n", i, entry, reinterpret_cast<const char*>(str));
        ++written;
    }
    fclose(f);
    printf("[mod] %d entradas (count=%u) en %s\n", written, count, path.c_str());
    fflush(stdout);
    return false;
}

// Orden de arranque del SDK: nninitStartup (monta el heap) antes de los constructores, luego nnMain.
// Al empezar cada hilo del juego (el principal y los de nn::os).
// Ojo: esto lo llaman TODOS los hilos del juego (host.thread_start), no solo el
// principal. El nombre se pone en game_thread(), que es el único que lo es.
void game_thread_start() {
    install_thread_altstack();
    tls::thread_start();
}

void* game_thread(void*) {
    // MONITOREO: el hilo principal lo crea el loader, no nn::os, así que no pasa por
    // set_pthread_name() y hereda el nombre del creador (en OHOS, "OS_FFRT_2_x" del
    // pool del sistema). Sin nombre propio no se puede separar en los logs ni atar
    // las esperas a su dueño.
    pthread_setname_np(pthread_self(), "GameThread");
    game_thread_start();
    using VoidFn = void (*)();
    if (auto startup = game_fn<VoidFn>(g_main, "nninitStartup")) {
        printf("→ nninitStartup\n");
        startup();
    }
    if (g_main.init) {
        // El DT_INIT del crt0 de Nintendo recorre él mismo el .init_array
        // (cuando __nnmusl_init_dso devuelve 0): no hay que correrlo otra vez.
        printf("→ DT_INIT (constructores)\n");
        reinterpret_cast<VoidFn>(g_main.addr(g_main.init))();
    } else {
        auto* ctors = reinterpret_cast<uint64_t*>(g_main.addr(g_main.init_array));
        size_t count = g_main.init_array_size / sizeof(uint64_t);
        printf("→ %zu constructores\n", count);
        for (size_t k = 0; k < count; k++)
            if (ctors[k] && ctors[k] != ~uint64_t{0}) reinterpret_cast<VoidFn>(ctors[k])();
    }
    // MONITOREO: sonda del inicializador global que arma el evento de arranque
    // (main+0x6c24ac0 en jp-16.0.2). Si este ctor no corre, el evento 0x12b66958
    // nunca se inicializa y los 8 subsistemas esperan para siempre. Se llama a mano
    // para ver si el problema es que .init_array no lo alcanza o que el ctor falla.
    // DIAGNÓSTICO: estado del evento global de arranque (main+0x12b66958).
    // Los 8 subsistemas que no arrancan esperan eventos que nunca se señalizan; este
    // es el del hilo principal. Con <datos>/signal_boot se señaliza a mano para
    // comprobar si el cuelgue se debe sólo a que falta ese signal.
    {
        const uintptr_t ev = 0x12b66958;
        if (ev + 8 < g_main.size) {
            const uintptr_t base = g_main.addr(ev);
            const auto* p32 = reinterpret_cast<const volatile uint32_t*>(base);
            const auto* p8 = reinterpret_cast<const volatile uint8_t*>(base);
            printf("→ evento global %p: state=%u auto_clear=%u initialized=%u\n",
                   reinterpret_cast<const void*>(base), p32[0], p8[4], p8[5]);
            fflush(stdout);
            // Ya probado: señalizar aquí a mano tumba el arranque (el evento espera a
            // que el render esté listo, no a que empiece). Se deja sólo la lectura.
        }
    }
    printf("→ nnMain\n");
    game_fn<VoidFn>(g_main, "nnMain")();
    printf("nnMain volvió\n");
    g_done = true;
    return nullptr;
}

}  // namespace

// libunwind (el de nuestra libc++abi, la que lanza y captura por el juego) busca las tablas de cada pc con
// dl_iterate_phdr. main no es un ELF cargado por bionic: se le añade a la lista con su text y su .eh_frame_hdr
// (la tabla de búsqueda binaria de sus ~360k FDE), o una excepción del juego no cruzaría sus propios frames.
// Oculta: solo la ve el libunwind enlazado en este mismo binario.
extern "C" __attribute__((visibility("hidden"))) int dl_iterate_phdr(int (*cb)(dl_phdr_info*, size_t, void*),
                                                                    void* data) {
    using Fn = int (*)(int (*)(dl_phdr_info*, size_t, void*), void*);
    static const Fn real = reinterpret_cast<Fn>(dlsym(RTLD_NEXT, "dl_iterate_phdr"));
    if (int r = real(cb, data)) return r;
    if (!g_main.base || !g_main.eh_frame_hdr) return 0;
    ElfW(Phdr) ph[2] = {};
    ph[0].p_type = PT_LOAD;
    ph[0].p_vaddr = g_main.seg_off[0];
    ph[0].p_memsz = g_main.seg_size[0];
    ph[1].p_type = PT_GNU_EH_FRAME;
    ph[1].p_vaddr = g_main.eh_frame_hdr;
    ph[1].p_memsz = g_main.eh_frame_hdr_end - g_main.eh_frame_hdr;
    dl_phdr_info info{};
    info.dlpi_addr = reinterpret_cast<ElfW(Addr)>(g_main.base);
    info.dlpi_name = "main";
    info.dlpi_phdr = ph;
    info.dlpi_phnum = 2;
    return cb(&info, sizeof info, data);
}

#ifdef MHRISE_LUA_DEBUG
#include "loader/application_lua.h"
#include "loader/tdb_lua.h"
#include "nnsdk/ini.h"
#include <filesystem>
#include <mutex>
#endif

#ifdef MHRISE_LUA_DEBUG
namespace {
void service_mod_ui_frame() {
    service_resident_mod_ui_frame(g_main);
}
}  // namespace
#endif

int nier_run(const RunConfig& cfg) {
    install_crash_handler();
    std::string err;
    if (!init_imports(cfg.nnsdk, err)) die(err);
    if (!load_nso(cfg.exefs + "/main", g_main, err)) die(err);
    const auto* profile = game_profile::for_build_id(g_main.build_id);
    if (!profile) die("unsupported MH Rise main build ID");
    const auto& routes = rutas::get();
    if (!routes.profile.empty() && routes.profile != profile->id)
        die("rutas.txt profile does not match the main build ID");
    // MONITOREO: vuelca los 269 modulos de via.Application (nombre + direccion del
    // entry) a <datos>/modules.txt. Con eso un wait_pc del watchdog se puede atar al
    // modulo que se quedo esperando, sin simbolos (main viene stripped).
    game_window::configure(g_main, cfg.window_width, cfg.window_height);
#ifdef MHRISE_LUA_DEBUG
    if (const char* priv = getenv("NIER_INTERNO")) {
        const auto framework = std::filesystem::path(priv) / "reframework";
        const auto scripts = framework / "autorun";
        // The Lua runtime only starts with a script folder, so there's always one: a script mod added while the game
        // runs then loads in place (the settings menu asks for a reload) instead of waiting for the next start
        std::error_code ignored;
        for (const char* dir : {"autorun", "data", "images", "fonts", "quests/spawn/stage", "data/quests/spawn/stage"})
            std::filesystem::create_directories(framework / dir, ignored);
        run_tdb_autorun(g_main, scripts);
    }
#endif
    bool have_sdk = load_nso(cfg.exefs + "/sdk", g_sdk, err);
    if (!have_sdk) printf("[aviso] sin sdk para las constantes: %s\n", err.c_str());
    register_module(&g_main);
    printf("main en %p (%.1f MB), %zu símbolos, %zu relocaciones\n", g_main.base, g_main.size / 1048576.0,
           g_main.symbols.size(), g_main.relocs.size());

    auto resolve = [&](const ElfSym& s) { return resolve_import(s, have_sdk ? &g_sdk : nullptr); };
    size_t player_update = 0;
#ifdef MHRISE_LUA_DEBUG
    if (const char* priv = getenv("NIER_INTERNO"))
        player_update = prepare_player_probe(g_main, std::filesystem::path(priv) / "reframework");
#endif
    if (!relocate(g_main, resolve, err) || !probe::install(g_main, err, player_update)) die(err);
#if defined(MHRISE_SPIN_WAIT_MODULE)
    spin::patch(g_main);
#endif
    if (!tls::patch(g_main, err) || !protect(g_main, err)) die(err);
    report_imports(cfg.list_stubs);

    NnsdkHost host{};
    host.game_malloc = game_fn<void* (*)(size_t)>(g_main, "malloc");
    host.game_free = game_fn<void (*)(void*)>(g_main, "free");
    host.game_new = game_fn<void* (*)(size_t)>(g_main, "_Znwm");
    host.game_delete = game_fn<void (*)(void*)>(g_main, "_ZdlPv");
    host.thread_start = game_thread_start;
    host.tls_template = tls::set_template;
    host.make_stub = make_named_stub;
    host.watch_writes = watch_writes;
    host.native_window = cfg.native_window;
    host.input = cfg.input;
    host.window_state = cfg.window_state;
    host.text_input = cfg.text_input;
    host.ask_text = cfg.ask_text;
#ifdef MHRISE_LUA_DEBUG
    if (profile->mod_ui_present_fallback)
        host.service_mod_ui_frame = service_mod_ui_frame;
#endif
    host.main_base = g_main.base;
    host.main_size = g_main.size;
    host.main_text_size = (size_t{g_main.seg_off[0]} + g_main.seg_size[0] + 0xFFF) & ~size_t{0xFFF};
    memcpy(host.main_build_id, g_main.build_id, sizeof host.main_build_id);
    if (!host.game_malloc || !host.game_free || !host.game_new || !host.game_delete)
        die("main no exporta malloc/free/new/delete");
    reinterpret_cast<void (*)(const NnsdkHost*)>(nnsdk_symbol("nnsdk_attach"))(&host);

    uint32_t stack = std::max<uint32_t>(npdm_stack_size(cfg.exefs + "/main.npdm"), 1 << 20);
    printf("hilo principal con %u KB de pila\n", stack / 1024);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, stack);
    pthread_t thread;
    if (pthread_create(&thread, &attr, game_thread, nullptr) != 0) die("pthread_create");

    // Watchdog: cada watchdog_seconds vuelca dónde está el hilo principal, sin pararlo. En la
    // segunda instantánea vuelca además todos los hilos del juego, uno detrás de otro.
    auto list_threads = reinterpret_cast<int (*)(pthread_t*, int)>(nnsdk_symbol("nnsdk_list_threads"));
    // DEPURACIÓN: con el fichero <datos>/hilos se vuelcan todos los hilos del juego en ese momento (p. ej. uno que
    // gasta un núcleo entero) y se borra el fichero.
    const char* data = getenv("NIER_DATA");
    const std::string threads_request = std::string(data ? data : ".") + "/hilos";
    bool dumped_modules = false;
    for (int tenths = 1, snapshots = 0; !g_done; tenths++) {
        usleep(100'000);
#ifdef MHRISE_LUA_DEBUG
        if (tenths % 10 == 0) poll_player_request();
#endif
        if (tenths % 10 == 0 && list_threads && access(threads_request.c_str(), F_OK) == 0) {
            unlink(threads_request.c_str());
            pthread_t others[64];
            int n = list_threads(others, 64);
            for (int k = 0; k < n; k++) {
                usleep(50'000);
                pthread_kill(others[k], SIGUSR2);
            }
        }
        // MONITOREO: cada 5 s, volcado de la tabla de LightEvents (esperas/signals por
        // objeto). Es lo que dice qué evento se quedó sin señalizar cuando el juego se cuelga.
        if (tenths % 50 == 0) {
            if (auto dump = reinterpret_cast<void (*)(const char*)>(nnsdk_symbol("nnsdk_dump_light_events")))
                dump("watchdog");
        }
        if (cfg.watchdog_seconds <= 0 || tenths % (cfg.watchdog_seconds * 10) != 0) continue;
        pthread_kill(thread, SIGUSR2);
        if (++snapshots != 2 || !list_threads) continue;
        pthread_t others[64];
        int n = list_threads(others, 64);
        for (int k = 0; k < n; k++) {
            usleep(50'000);
            pthread_kill(others[k], SIGUSR2);
        }
    }
    pthread_join(thread, nullptr);
    return 0;
}
