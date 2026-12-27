#pragma once
#include <cstdint>
struct Module;
namespace rise { struct Tdb; }
namespace rise_touch {
enum State : unsigned {
    Menu = 1, HuntHud = 2, CanRun = 4, ItemPouch = 16, Village = 32, Loading = 64,
    RunR = 128, RunZr = 256,
    WirebugL = 8192, WirebugZl = 16384, WirebugR = 32768, WirebugZr = 65536
};
constexpr bool wirebug_state_active(unsigned state) {
    return (state & (HuntHud | Village)) != 0 && (state & (Menu | ItemPouch | Loading)) == 0;
}
void update(const Module &, rise::Tdb &, uintptr_t context, uintptr_t manager, uintptr_t encoded_base);
unsigned state();
bool radial_geometry(float out[6]);
void interacting(bool active);
}
