#pragma once
#include <cstdint>
struct Module;
namespace rise { struct Tdb; }
namespace rise_menu_pointer {
// Normalized screen coordinates; down/up must hit the same live menu item.
void point(int action, float x, float y, void (*confirm)(bool));
// Task item-pouch drag selects its live grid item; a short tap separately confirms it.
void item_pouch_point(int action, float x, float y, void (*confirm)(bool));
void update(const Module &, rise::Tdb &, uintptr_t context, uintptr_t manager, uintptr_t base);
}
