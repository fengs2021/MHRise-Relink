/* Bionic availability / nullability macros for Android NDK headers compiled
   against OHOS libc++ (no bionic headers). */
/* The Android headers under compat-stubs/include/android use off64_t, which the
   NDK's bionic turns on with _LARGEFILE64_SOURCE; OHOS's sys/types.h only maps
   it under _LARGEFILE64_SOURCE or _GNU_SOURCE, and nothing in this build sets
   either, so the SDK headers see an unknown type. The Apple arm already typedefs
   it in asset_manager.h for the same gap; this puts the same typedef where every
   TU sees it, since -include ranges-compat.h is on all of them. */
#if !defined(__ANDROID__) && !defined(__APPLE__) && !defined(off64_t)
#include <sys/types.h>
typedef off_t off64_t;
#endif
#ifndef __INTRODUCED_IN
#define __INTRODUCED_IN(x)
#endif
#ifndef __BIONIC_AVAILABILITY_GUARD
#define __BIONIC_AVAILABILITY_GUARD(x)
#endif
#ifndef __INTRODUCED_IN_FUTURE
#define __INTRODUCED_IN_FUTURE
#endif
#ifndef __INTRODUCED_IN_32
#define __INTRODUCED_IN_32(x)
#endif
#ifndef __INTRODUCED_IN_64
#define __INTRODUCED_IN_64(x)
#endif
/* OHOS libc++ (Clang 15) lacks C++20 std::ranges algorithms used by Eden's
   shader recompiler. Injected via -include from ohos/scripts/deps.env.
   Thin wrappers over the equivalent classic <algorithm> functions. */
#pragma once
#ifdef __cplusplus
#include <algorithm>
#include <functional>
#include <iterator>
namespace std { namespace ranges {

template <class R, class T>
constexpr auto find(R&& r, const T& v) {
    return std::find(std::begin(r), std::end(r), v);
}
template <class R, class T, class P>
constexpr auto find(R&& r, const T& v, P p) {
    return std::find_if(std::begin(r), std::end(r),
                        [&](const auto& x) { return std::invoke(p, x) == v; });
}
template <class R, class P>
constexpr auto find_if(R&& r, P p) {
    return std::find_if(std::begin(r), std::end(r), p);
}
template <class R, class P>
constexpr auto find_if_not(R&& r, P p) {
    return std::find_if_not(std::begin(r), std::end(r), p);
}
// Member-pointer projections (&Voice::playing) go through std::invoke, which is what
// ranges::any_of accepts; a bare callable still works the same way.
template <class R, class P>
constexpr bool any_of(R&& r, P p) {
    return std::any_of(std::begin(r), std::end(r),
                       [&](const auto& x) { return static_cast<bool>(std::invoke(p, x)); });
}
template <class R, class P>
constexpr bool none_of(R&& r, P p) {
    return std::none_of(std::begin(r), std::end(r),
                        [&](const auto& x) { return static_cast<bool>(std::invoke(p, x)); });
}
template <class R, class F>
constexpr F for_each(R&& r, F f) {
    return std::for_each(std::begin(r), std::end(r), f);
}
template <class R, class T>
constexpr auto lower_bound(R&& r, const T& v) {
    return std::lower_bound(std::begin(r), std::end(r), v);
}
template <class R, class T, class P>
constexpr auto lower_bound(R&& r, const T& v, std::less<> c, P p) {
    return std::lower_bound(std::begin(r), std::end(r), v,
        [&](const auto& x, const auto& y) { return std::invoke(c, std::invoke(p, x), y); });
}
template <class R>
constexpr auto adjacent_find(R&& r) {
    return std::adjacent_find(std::begin(r), std::end(r));
}
template <class R, class P, class Proj>
constexpr auto adjacent_find(R&& r, P p, Proj proj) {
    return std::adjacent_find(std::begin(r), std::end(r),
        [&](const auto& a, const auto& b) { return std::invoke(p, std::invoke(proj, a), std::invoke(proj, b)); });
}
template <class R, class Comp>
constexpr void sort(R&& r, Comp c) {
    std::sort(std::begin(r), std::end(r), c);
}
template <class R>
constexpr void sort(R&& r) {
    std::sort(std::begin(r), std::end(r));
}

}}  // namespace std::ranges
#endif  // __cplusplus
