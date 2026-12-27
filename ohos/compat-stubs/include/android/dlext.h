#ifndef _ANDROID_DLEXT_H
#define _ANDROID_DLEXT_H
#include <dlfcn.h>
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
struct android_namespace_t;
struct android_dlextinfo {
    uint64_t flags;
    void* reserved_addr;
    size_t reserved_size;
    int relro_fd;
    int library_fd;
    struct android_namespace_t* library_namespace;
};
typedef struct android_dlextinfo android_dlextinfo;
#define ANDROID_DLEXT_USE_NAMESPACE 0x2000
#define ANDROID_DLEXT_USE_LIBRARY_FD 0x04
struct android_namespace_t* android_create_namespace(const char*, const char*, const char*, uint64_t, const char*, struct android_namespace_t*);
void* android_dlopen_ext(const char*, int, const struct android_dlextinfo*);
#ifdef __cplusplus
}
#endif
#endif
