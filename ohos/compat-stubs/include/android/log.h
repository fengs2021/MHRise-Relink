#ifndef ANDROID_LOG_H
#define ANDROID_LOG_H
#include <stdio.h>
#define ANDROID_LOG_VERBOSE 2
#define ANDROID_LOG_DEBUG 3
#define ANDROID_LOG_INFO 4
#define ANDROID_LOG_WARN 5
#define ANDROID_LOG_ERROR 6
#define __android_log_print(p,t,f,...) fprintf(stderr,f,##__VA_ARGS__)
#define __android_log_vprint(p,t,f,ap) vfprintf(stderr,f,ap)
#endif
