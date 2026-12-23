#pragma once
// <android/log.h> replacement for the OHOS port: the loader files keep their
// Android log calls, and on MHRISE_OHOS those calls land in hilog instead.
// Android builds keep including the NDK header untouched.
#if defined(MHRISE_OHOS)
#include <hilog/log.h>
#include <cstdarg>
#include <cstdio>

#define MHRISE_LOADER_LOG_DOMAIN 0x4D485249  // "MHRi"

#ifndef ANDROID_LOG_VERBOSE
#define ANDROID_LOG_VERBOSE 2
#define ANDROID_LOG_DEBUG 3
#define ANDROID_LOG_INFO 4
#define ANDROID_LOG_WARN 5
#define ANDROID_LOG_ERROR 6
#endif

// Some loader headers still pull the NDK-compat <android/log.h>, whose macros
// would rewrite the shim definitions below. Drop them for this translation unit.
#ifdef __android_log_print
#undef __android_log_print
#endif
#ifdef __android_log_write
#undef __android_log_write
#endif

namespace rise_log_detail {
inline LogLevel level(int priority) {
  if (priority >= ANDROID_LOG_ERROR) return LOG_ERROR;
  if (priority >= ANDROID_LOG_WARN) return LOG_WARN;
  if (priority >= ANDROID_LOG_INFO) return LOG_INFO;
  return LOG_DEBUG;
}
inline int write(int priority, const char *tag, const char *message) {
  OH_LOG_Print(LOG_APP, level(priority), MHRISE_LOADER_LOG_DOMAIN, tag ? tag : "RiseLua", "%{public}s",
               message ? message : "");
  return 0;
}
}  // namespace rise_log_detail

inline int __android_log_write(int priority, const char *tag, const char *message) {
  return rise_log_detail::write(priority, tag, message);
}
inline int __android_log_print(int priority, const char *tag, const char *fmt, ...) {
  char buffer[1024];
  va_list args;
  va_start(args, fmt);
  vsnprintf(buffer, sizeof(buffer), fmt ? fmt : "", args);
  va_end(args);
  return rise_log_detail::write(priority, tag, buffer);
}
#else
#include <android/log.h>
#endif
