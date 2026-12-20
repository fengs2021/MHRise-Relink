// Demuxer de MP4 con FFmpeg (solo libavformat; la decodificación sigue en MediaCodec). Se usa cuando
// AMediaExtractor abre el vídeo pero no encuentra ninguna pista (visto en un Snapdragon 7+ Gen 2: el juego se
// quedaba esperando el vídeo para siempre). Si el proyecto se compila sin FFmpeg (MHRISE_FFMPEG sin definir),
// open() devuelve nullptr y todo queda como antes.
#pragma once

#include <media/NdkMediaFormat.h>

#include <cstddef>
#include <cstdint>
#include <sys/types.h>
#include <vector>

namespace movie_ff {

struct Demuxer;

// El bloque `data` debe vivir hasta destroy(). nullptr si FFmpeg no está o no entiende el contenedor.
Demuxer* open(const uint8_t* data, size_t size);
void destroy(Demuxer*);

int track_count(Demuxer*);
AMediaFormat* track_format(Demuxer*, int track);  // nuevo; lo libera quien llama
// Parámetros de códec de la pista, tal cual los dejó avformat al abrir el contenedor.
// El decoder tiene que arrancar de aquí (avcodec_parameters_to_context) y no de lo que
// se pueda reconstruir a mano desde el AMediaFormat: es lo que lleva el extradata que
// avformat ya normalizó. Devuelve nullptr si la pista no existe.
const void* track_codecpar(Demuxer*, int track);
bool select_track(Demuxer*, int track, bool on);
int next_track(Demuxer*);        // pista de la próxima muestra; -1 al acabarse
int64_t sample_time(Demuxer*);   // µs; -1 si no hay muestra
bool sample_sync(Demuxer*);
ssize_t sample_size(Demuxer*);   // -1 si no hay muestra
ssize_t read_sample(Demuxer*, uint8_t* out, size_t capacity);
bool advance(Demuxer*);          // false al acabarse
bool seek(Demuxer*, int64_t time_us, bool forward);
int64_t duration_us(Demuxer*);   // la más larga de las pistas

// Decodificador de audio AAC por software (libavcodec). El MP4 del juego lleva la pista
// AAC en el mismo archivo que el vídeo, y el backend de MediaCodec de OHOS no da decoder
// de audio, así que el intro se quedaba sin poder consumir esas muestras.
// sw_audio_open recibe el AudioSpecificConfig (csd-0 de la pista).
struct SwAudio;
struct SwAudioFrame {
    int64_t pts_us = 0;
    int channels = 0, sample_rate = 0;
    std::vector<uint8_t> pcm;  // entrelazado, entero con signo (S16 o el que dé el decoder)
};
SwAudio* sw_audio_open(const uint8_t* csd0, size_t n0);
// Muestreo y canales del decoder de audio ya abierto (0 si no lo está).
int sw_audio_sample_rate(SwAudio*);
int sw_audio_channels(SwAudio*);
SwAudio* sw_audio_open_par(const void* codecpar, const uint8_t* csd0, size_t n0);
void sw_audio_close(SwAudio*);
void sw_audio_flush(SwAudio*);
void sw_audio_decode(SwAudio*, const uint8_t* data, size_t size, int64_t pts_us, std::vector<SwAudioFrame>* out);

// Decodificador H.264 por software (libavcodec). Entrada Annex B (lo que da el demuxer de arriba), salida NV12
// compacto. Sirve cuando el decoder por hardware de MediaCodec se atasca (visto en un Snapdragon 7+ Gen 2).
// sw_open devuelve nullptr si FFmpeg no está o no trae el decoder H.264.
struct SwVideo;
struct SwFrame {
    int64_t pts_us = 0;
    int width = 0, height = 0;
    bool eos = false;
    std::vector<uint8_t> nv12;
};
SwVideo* sw_open(const uint8_t* csd0, size_t n0, const uint8_t* csd1, size_t n1);
// Como sw_open, pero partiendo de los AVCodecParameters de la pista (extradata incluido,
// ya normalizado por avformat). Es el camino bueno: reconstruir el extradata a mano
// desde csd-0/csd-1 es frágil y con este contenedor no bastaba.
SwVideo* sw_open_par(const void* codecpar, const uint8_t* csd0, size_t n0, const uint8_t* csd1, size_t n1);
void sw_close(SwVideo*);
void sw_flush(SwVideo*);
// data == nullptr: vacía el decoder. Añade a `out` los frames que salgan.
void sw_decode(SwVideo*, const uint8_t* data, size_t size, int64_t pts_us, std::vector<SwFrame>* out);

}  // namespace movie_ff
