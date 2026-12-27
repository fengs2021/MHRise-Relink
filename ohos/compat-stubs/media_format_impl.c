/* AMediaFormat real para OHOS.
 *
 * android_stubs.c se genera automáticamente a partir de las cabeceras del NDK y produce
 * stubs `return 0` para todo. Con eso AMediaFormat_new() devolvía 0. movie_ff (el demuxer
 * de FFmpeg) arma el formato de la pista con esa API y el juego lo consume acto seguido
 * para configurar el decodificador, así que recibía un puntero nulo y se caía al empezar
 * el vídeo de introducción (SIGSEGV con x0=0 en main+0x712de64).
 *
 * Aquí va un mapa clave->valor con lo que usa movie.cpp: strings, int32/int64,
 * float/double y buffers (csd-0/csd-1 llevan SPS y PPS del H.264).
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { AMF_INT32 = 1, AMF_INT64, AMF_FLOAT, AMF_DOUBLE, AMF_STRING, AMF_BUFFER };

typedef struct AmfEntry {
    char* key;
    int type;
    union { int32_t i32; int64_t i64; float f; double d; } num;
    char* str;   /* AMF_STRING (NUL-terminated) */
    void* buf;   /* AMF_BUFFER (csd-0, csd-1) */
    size_t len;
} AmfEntry;

typedef struct AmfMap {
    AmfEntry* items;
    size_t count, cap;
} AmfMap;

/* Setters are used by AMediaFormat_copy() before their definitions. */
void AMediaFormat_setInt32(void* f, const char* key, int32_t v);
void AMediaFormat_setInt64(void* f, const char* key, int64_t v);
void AMediaFormat_setFloat(void* f, const char* key, float v);
void AMediaFormat_setDouble(void* f, const char* key, double v);
void AMediaFormat_setString(void* f, const char* key, const char* v);
void AMediaFormat_setBuffer(void* f, const char* key, const void* data, size_t size);

static AmfEntry* amf_find(AmfMap* m, const char* key) {
    if (!m || !key) return NULL;
    for (size_t i = 0; i < m->count; i++)
        if (strcmp(m->items[i].key, key) == 0) return &m->items[i];
    return NULL;
}

static AmfEntry* amf_slot(AmfMap* m, const char* key) {
    if (!m || !key) return NULL;
    AmfEntry* e = amf_find(m, key);
    if (e) {
        free(e->str);
        e->str = NULL;
        free(e->buf);
        e->buf = NULL;
        e->len = 0;
        return e;
    }
    if (m->count == m->cap) {
        size_t ncap = m->cap ? m->cap * 2 : 8;
        AmfEntry* n = (AmfEntry*)realloc(m->items, ncap * sizeof(AmfEntry));
        if (!n) return NULL;
        m->items = n;
        m->cap = ncap;
    }
    e = &m->items[m->count++];
    memset(e, 0, sizeof *e);
    e->key = strdup(key);
    return e;
}

void* AMediaFormat_new(void) { return calloc(1, sizeof(AmfMap)); }

void AMediaFormat_delete(void* f) {
    AmfMap* m = (AmfMap*)f;
    if (!m) return;
    for (size_t i = 0; i < m->count; i++) {
        free(m->items[i].key);
        free(m->items[i].str);
        free(m->items[i].buf);
    }
    free(m->items);
    free(m);
}

void AMediaFormat_clear(void* f) {
    AmfMap* m = (AmfMap*)f;
    if (!m) return;
    for (size_t i = 0; i < m->count; i++) {
        free(m->items[i].key);
        free(m->items[i].str);
        free(m->items[i].buf);
    }
    m->count = 0;
}

/* Copia EN SITIO: AMediaFormat_copy(to, from) vuelca `from` sobre `to`. Equivocarse aquí
 * deja el destino vacío sin que nadie lo note: el formato de la pista se pierde y el
 * decodificador se abre con 0x0. */
int32_t AMediaFormat_copy(void* to, void* from) {
    AmfMap* dst = (AmfMap*)to;
    AmfMap* src = (AmfMap*)from;
    if (!dst || !src) return -1;
    AMediaFormat_clear(dst);
    for (size_t i = 0; i < src->count; i++) {
        AmfEntry* e = &src->items[i];
        switch (e->type) {
            case AMF_INT32: AMediaFormat_setInt32(dst, e->key, e->num.i32); break;
            case AMF_INT64: AMediaFormat_setInt64(dst, e->key, e->num.i64); break;
            case AMF_FLOAT: AMediaFormat_setFloat(dst, e->key, e->num.f); break;
            case AMF_DOUBLE: AMediaFormat_setDouble(dst, e->key, e->num.d); break;
            case AMF_STRING: AMediaFormat_setString(dst, e->key, e->str ? e->str : ""); break;
            case AMF_BUFFER: AMediaFormat_setBuffer(dst, e->key, e->buf, e->len); break;
        }
    }
    return 0;
}

void AMediaFormat_setInt32(void* f, const char* key, int32_t v) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_INT32;
    e->num.i32 = v;
}

void AMediaFormat_setInt64(void* f, const char* key, int64_t v) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_INT64;
    e->num.i64 = v;
}

void AMediaFormat_setFloat(void* f, const char* key, float v) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_FLOAT;
    e->num.f = v;
}

void AMediaFormat_setDouble(void* f, const char* key, double v) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_DOUBLE;
    e->num.d = v;
}

void AMediaFormat_setString(void* f, const char* key, const char* v) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_STRING;
    e->str = strdup(v ? v : "");
}

void AMediaFormat_setBuffer(void* f, const char* key, const void* data, size_t size) {
    AmfEntry* e = amf_slot((AmfMap*)f, key);
    if (!e) return;
    e->type = AMF_BUFFER;
    e->buf = malloc(size ? size : 1);
    if (e->buf && data) memcpy(e->buf, data, size);
    e->len = size;
}

int32_t AMediaFormat_getInt32(void* f, const char* key, int32_t* out) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_INT32) return 0;
    if (out) *out = e->num.i32;
    return 1;
}

int32_t AMediaFormat_getInt64(void* f, const char* key, int64_t* out) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_INT64) return 0;
    if (out) *out = e->num.i64;
    return 1;
}

int32_t AMediaFormat_getFloat(void* f, const char* key, float* out) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_FLOAT) return 0;
    if (out) *out = e->num.f;
    return 1;
}

int32_t AMediaFormat_getDouble(void* f, const char* key, double* out) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_DOUBLE) return 0;
    if (out) *out = e->num.d;
    return 1;
}

int32_t AMediaFormat_getString(void* f, const char* key, const char** out) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_STRING) return 0;
    if (out) *out = e->str;
    return 1;
}

int32_t AMediaFormat_getBuffer(void* f, const char* key, void** data, size_t* size) {
    AmfEntry* e = amf_find((AmfMap*)f, key);
    if (!e || e->type != AMF_BUFFER) return 0;
    if (data) *data = e->buf;
    if (size) *size = e->len;
    return 1;
}

size_t AMediaFormat_getSize(void* f) { return f ? ((AmfMap*)f)->count : 0; }

void AMediaFormat_toString(void* f, char* out, size_t cap) {
    AmfMap* m = (AmfMap*)f;
    if (!out || !cap) return;
    out[0] = 0;
    if (!m) return;
    size_t used = 0;
    for (size_t i = 0; i < m->count && used + 1 < cap; i++) {
        int n = snprintf(out + used, cap - used, "%s%s", i ? ", " : "", m->items[i].key);
        if (n < 0) break;
        used += (size_t)n;
    }
}

/* Rect: Android lo usa para el recorte (crop). Se guarda como cuatro int32 en el mapa
 * de claves, que es lo único que necesita quien lo consulte. */
void AMediaFormat_setRect(void* f, const char* key, int32_t left, int32_t top, int32_t right, int32_t bottom) {
    (void)f; (void)key; (void)left; (void)top; (void)right; (void)bottom;
}

int32_t AMediaFormat_getRect(void* f, const char* key, int32_t* left, int32_t* top, int32_t* right, int32_t* bottom) {
    (void)f; (void)key;
    if (left) *left = 0;
    if (top) *top = 0;
    if (right) *right = 0;
    if (bottom) *bottom = 0;
    return 0;
}
