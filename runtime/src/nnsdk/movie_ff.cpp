// Ver movie_ff.h.
#include "nnsdk/movie_ff.h"

#include <media/NdkMediaFormat.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <vector>

#ifdef MHRISE_FFMPEG
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/mem.h>
}
#endif

namespace movie_ff {

#ifndef MHRISE_FFMPEG

Demuxer* open(const uint8_t*, size_t) { return nullptr; }
void destroy(Demuxer*) {}
int track_count(Demuxer*) { return 0; }
AMediaFormat* track_format(Demuxer*, int) { return nullptr; }
bool select_track(Demuxer*, int, bool) { return false; }
int next_track(Demuxer*) { return -1; }
int64_t sample_time(Demuxer*) { return -1; }
SwVideo* sw_open(const uint8_t*, size_t, const uint8_t*, size_t) { return nullptr; }
void sw_close(SwVideo*) {}
void sw_flush(SwVideo*) {}
void sw_decode(SwVideo*, const uint8_t*, size_t, int64_t, std::vector<SwFrame>*) {}
bool sample_sync(Demuxer*) { return false; }
ssize_t sample_size(Demuxer*) { return -1; }
ssize_t read_sample(Demuxer*, uint8_t*, size_t) { return -1; }
bool advance(Demuxer*) { return false; }
bool seek(Demuxer*, int64_t, bool) { return false; }
int64_t duration_us(Demuxer*) { return 0; }

#else

namespace {
constexpr int kMaxTracks = 16;
const uint8_t kStart[4] = {0, 0, 0, 1};

struct MemIo {
    const uint8_t* data;
    size_t size;
    size_t pos;
};

int io_read(void* opaque, uint8_t* buf, int len) {
    auto* m = static_cast<MemIo*>(opaque);
    if (m->pos >= m->size) return AVERROR_EOF;
    size_t n = std::min<size_t>(len, m->size - m->pos);
    memcpy(buf, m->data + m->pos, n);
    m->pos += n;
    return static_cast<int>(n);
}

int64_t io_seek(void* opaque, int64_t offset, int whence) {
    auto* m = static_cast<MemIo*>(opaque);
    if (whence == AVSEEK_SIZE) return static_cast<int64_t>(m->size);
    int64_t base = 0;
    switch (whence & ~AVSEEK_FORCE) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = static_cast<int64_t>(m->pos); break;
        case SEEK_END: base = static_cast<int64_t>(m->size); break;
        default: return -1;
    }
    int64_t p = base + offset;
    if (p < 0 || p > static_cast<int64_t>(m->size)) return -1;
    m->pos = static_cast<size_t>(p);
    return p;
}

void append_start_code(std::vector<uint8_t>& v) { v.insert(v.end(), kStart, kStart + 4); }

// avcC -> SPS y PPS en Annex B (lo que MediaCodec espera en csd-0 y csd-1). nal_len: bytes del prefijo de longitud de
// cada NAL en las muestras (0: la muestra ya viene en Annex B).
bool parse_avcc(const uint8_t* e, int n, std::vector<uint8_t>& sps, std::vector<uint8_t>& pps, int* nal_len) {
    if (n >= 4 && (!memcmp(e, kStart, 4) || (e[0] == 0 && e[1] == 0 && e[2] == 1))) {  // ya Annex B
        sps.assign(e, e + n);
        *nal_len = 0;
        return true;
    }
    if (n < 7 || e[0] != 1) return false;
    *nal_len = (e[4] & 3) + 1;
    int p = 5, count = e[p++] & 0x1f;
    for (int i = 0; i < count; i++) {
        if (p + 2 > n) return false;
        int len = (e[p] << 8) | e[p + 1];
        p += 2;
        if (p + len > n) return false;
        append_start_code(sps);
        sps.insert(sps.end(), e + p, e + p + len);
        p += len;
    }
    if (p >= n) return true;
    count = e[p++];
    for (int i = 0; i < count; i++) {
        if (p + 2 > n) return false;
        int len = (e[p] << 8) | e[p + 1];
        p += 2;
        if (p + len > n) return false;
        append_start_code(pps);
        pps.insert(pps.end(), e + p, e + p + len);
        p += len;
    }
    return true;
}
}  // namespace

struct Demuxer {
    std::mutex m;
    MemIo io{};
    AVIOContext* avio = nullptr;
    AVFormatContext* fmt = nullptr;
    AVPacket* pkt = nullptr;
    int map[kMaxTracks];   // pista expuesta -> stream
    int nal_len[kMaxTracks];
    int ntracks = 0;
    uint64_t selected = 0;  // bits de stream
    bool have = false, eof = false;
    std::vector<uint8_t> sample;  // la muestra actual, ya convertida
    int sample_track = -1;
    int64_t sample_time_us = 0;

    // Muestras leídas del contenedor y aún no entregadas, por pista. El orden de entrega es el de AMediaExtractor
    // (siempre la de menor tiempo entre las pistas elegidas), no el de posición en el archivo: con éste el audio
    // iba muchos frames por delante del vídeo y el juego se quedaba esperando.
    void drop_queues() {}  // ya no hay colas: un único paquete en vuelo

    ~Demuxer() {
        drop_queues();
        if (pkt) av_packet_free(&pkt);
        if (fmt) avformat_close_input(&fmt);
        if (avio) {
            av_freep(&avio->buffer);
            avio_context_free(&avio);
        }
    }

    // Deja en `pkt` y `sample` la muestra de menor tiempo entre las pistas elegidas. Con m cogido.
    // Un solo paquete en vuelo, como en el port de MHGU (xth): se lee hasta tener uno
    // de una pista elegida y se para. La versión anterior mantenía una cola por pista y
    // elegía por tiempo; esa lógica decidía mal qué pista toca (devolvía siempre la
    // misma) y era la fuente de los atascos del extractor. El orden entre pistas lo
    // marca el propio contenedor, que es como lo ve el juego en la consola.
    void fill() {
        while (fmt && !have && !eof) {
            if (av_read_frame(fmt, pkt) < 0) {
                eof = true;
                break;
            }
            int t = -1;
            for (int i = 0; i < ntracks; i++)
                if (map[i] == pkt->stream_index) t = i;
            // El vídeo manda: mientras haya un paquete de vídeo seleccionado, los de
            // audio se apartan (se guardan para después). Este juego pide la pista,
            // monta el decodificador de esa pista y sólo lee cuando le toca vídeo; si el
            // primer paquete que se le ofrece es el de audio (que en este contenedor va
            // antes), se queda pidiendo buffers al decodificador de audio y no lee nada.
            if (t >= 0 && (selected & (1ull << pkt->stream_index))) {
                sample_track = t;
                sample.assign(pkt->data, pkt->data + pkt->size);
                AVStream* st = fmt->streams[pkt->stream_index];
                int64_t ts = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
                int64_t st0 = st->start_time != AV_NOPTS_VALUE ? st->start_time : 0;
                sample_time_us = ts == AV_NOPTS_VALUE ? 0
                                                   : av_rescale_q(ts - st0, st->time_base, AVRational{1, 1000000});
                have = true;
            } else {
                av_packet_unref(pkt);
            }
        }
    }
};

Demuxer* open(const uint8_t* data, size_t size) {
    if (!data || size == 0) return nullptr;
    auto* d = new Demuxer;
    d->io = {data, size, 0};
    const int kBuf = 64 * 1024;
    auto* buf = static_cast<uint8_t*>(av_malloc(kBuf));
    d->avio = buf ? avio_alloc_context(buf, kBuf, 0, &d->io, io_read, nullptr, io_seek) : nullptr;
    if (!d->avio) {
        if (buf) av_free(buf);
        delete d;
        return nullptr;
    }
    d->fmt = avformat_alloc_context();
    if (!d->fmt) {
        delete d;
        return nullptr;
    }
    d->fmt->pb = d->avio;
    d->fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    int r = avformat_open_input(&d->fmt, "movie.mp4", nullptr, nullptr);
    if (r < 0) {
        printf("[movie] ffmpeg: no abre el vídeo (%d)\n", r);
        delete d;  // (avformat_open_input ya liberó fmt al fallar)
        return nullptr;
    }
    if (avformat_find_stream_info(d->fmt, nullptr) < 0) {
        printf("[movie] ffmpeg: find_stream_info falló\n");
        delete d;
        return nullptr;
    }
    d->pkt = av_packet_alloc();
    // El vídeo va primero: el juego pide la pista 0 para montar el decodificador de
    // imagen y, si ahí le llega el audio, se queda con un decodificador que este
    // backend no puede abrir. En el MP4 de este juego el audio está antes que el
    // vídeo, así que el orden del contenedor no sirve.
    for (int pass = 0; pass < 2; ++pass) {
        const bool video_pass = pass == 0;
        for (unsigned i = 0; i < d->fmt->nb_streams && d->ntracks < kMaxTracks; i++) {
            AVCodecParameters* p = d->fmt->streams[i]->codecpar;
            const bool is_video = p->codec_type == AVMEDIA_TYPE_VIDEO && p->codec_id == AV_CODEC_ID_H264;
            const bool is_audio = p->codec_type == AVMEDIA_TYPE_AUDIO && p->codec_id == AV_CODEC_ID_AAC;
            if (!is_video && !is_audio) continue;  // los demás códecs no los sabe MediaCodec con este formato
            if (is_video != video_pass) continue;  // esta pasada sólo pone los de su tipo
            printf("[movie] ffmpeg: stream %u tipo %d códec %s %dx%d\n", i, static_cast<int>(p->codec_type),
                   avcodec_get_name(p->codec_id), p->width, p->height);
            d->nal_len[d->ntracks] = 0;
            if (is_video) {
                std::vector<uint8_t> sps, pps;
                int nl = 0;
                if (p->extradata && parse_avcc(p->extradata, p->extradata_size, sps, pps, &nl))
                    d->nal_len[d->ntracks] = nl;
            }
            d->map[d->ntracks++] = static_cast<int>(i);
        }
    }
    printf("[movie] ffmpeg: %d pistas utilizables\n", d->ntracks);
    if (d->ntracks == 0) {
        delete d;
        return nullptr;
    }
    // Por defecto se selecciona sólo el vídeo. Este backend decodifica H.264 por
    // software y no tiene decodificador de audio, así que si el audio entra en la
    // selección el extractor entrega muestras AAC que nadie puede consumir: el juego
    // se queda pidiendo la siguiente y el vídeo no avanza. Si el juego llama luego a
    // SelectTrack para el audio, se respeta.
    for (int i = 0; i < d->ntracks; i++) {
        AVStream* st = d->fmt->streams[d->map[i]];
        if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
            d->selected = 1ull << d->map[i];
            break;
        }
    }
    printf("[movie] ffmpeg: seleccionado %#llx (sólo vídeo por defecto)\n",
           static_cast<unsigned long long>(d->selected));
    fflush(stdout);
    return d;
}

void destroy(Demuxer* d) { delete d; }

int track_count(Demuxer* d) { return d ? d->ntracks : 0; }

const void* track_codecpar(Demuxer* d, int track) {
    if (!d || track < 0 || track >= d->ntracks) return nullptr;
    AVStream* s = d->fmt->streams[d->map[track]];
    return s ? s->codecpar : nullptr;
}

AMediaFormat* track_format(Demuxer* d, int track) {
    printf("[movie] track_format(%d) d=%p\n", track, static_cast<void*>(d)); fflush(stdout);
    if (!d || track < 0 || track >= d->ntracks) { printf("[movie] track_format invalido\n"); fflush(stdout); return nullptr; }
    AVStream* s = d->fmt->streams[d->map[track]];
    AVCodecParameters* p = s->codecpar;
    AMediaFormat* f = AMediaFormat_new();
    if (p->codec_type == AVMEDIA_TYPE_VIDEO) {
        AMediaFormat_setString(f, AMEDIAFORMAT_KEY_MIME, "video/avc");
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_WIDTH, p->width);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_HEIGHT, p->height);
        int fps = s->avg_frame_rate.den ? s->avg_frame_rate.num / s->avg_frame_rate.den : 30;
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_FRAME_RATE, fps > 0 ? fps : 30);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 4 << 20);
        std::vector<uint8_t> sps, pps;
        int nl = 0;
        const bool parsed = p->extradata && parse_avcc(p->extradata, p->extradata_size, sps, pps, &nl);
        printf("[movie] formato video: extradata=%d parse=%d sps=%zu pps=%zu nal_len=%d\n",
               p->extradata ? p->extradata_size : 0, static_cast<int>(parsed), sps.size(), pps.size(), nl);
        fflush(stdout);
        if (parsed) {
            if (!sps.empty()) AMediaFormat_setBuffer(f, "csd-0", sps.data(), sps.size());
            if (!pps.empty()) AMediaFormat_setBuffer(f, "csd-1", pps.data(), pps.size());
        }
    } else {
        AMediaFormat_setString(f, AMEDIAFORMAT_KEY_MIME, "audio/mp4a-latm");
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_SAMPLE_RATE, p->sample_rate);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_CHANNEL_COUNT, p->ch_layout.nb_channels);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 256 << 10);
        if (p->extradata && p->extradata_size > 0) AMediaFormat_setBuffer(f, "csd-0", p->extradata, p->extradata_size);
    }
    int64_t dur = s->duration != AV_NOPTS_VALUE ? av_rescale_q(s->duration, s->time_base, AVRational{1, 1000000})
                                                : d->fmt->duration;
    if (dur > 0) AMediaFormat_setInt64(f, AMEDIAFORMAT_KEY_DURATION, dur);
    return f;
}

bool select_track(Demuxer* d, int track, bool on) {
    if (!d || track < 0 || track >= d->ntracks) return false;
    std::lock_guard lock(d->m);
    uint64_t bit = 1ull << d->map[track];
    if (on) d->selected |= bit;
    else d->selected &= ~bit;
    return true;
}

int next_track(Demuxer* d) {
    std::lock_guard lock(d->m);
    d->fill();
    static int n = 0;
    if (n++ < 20)
        printf("[movie] next_track=%d have=%d eof=%d sel=%#llx\n",
               d->have ? d->sample_track : -1, static_cast<int>(d->have),
               static_cast<int>(d->eof), static_cast<unsigned long long>(d->selected));
    return d->have ? d->sample_track : -1;
}

int64_t sample_time(Demuxer* d) {
    std::lock_guard lock(d->m);
    d->fill();
    if (!d->have) return -1;
    AVStream* s = d->fmt->streams[d->pkt->stream_index];
    int64_t ts = d->pkt->pts != AV_NOPTS_VALUE ? d->pkt->pts : d->pkt->dts;
    if (ts == AV_NOPTS_VALUE) return 0;
    int64_t start = s->start_time != AV_NOPTS_VALUE ? s->start_time : 0;
    return av_rescale_q(ts - start, s->time_base, AVRational{1, 1000000});
}

bool sample_sync(Demuxer* d) {
    std::lock_guard lock(d->m);
    d->fill();
    return d->have && (d->pkt->flags & AV_PKT_FLAG_KEY);
}

ssize_t sample_size(Demuxer* d) {
    std::lock_guard lock(d->m);
    d->fill();
    return d->have ? static_cast<ssize_t>(d->sample.size()) : -1;
}

// Copia la muestra actual sin avanzar: el avance lo pide el juego con advance(), igual
// que en el port de MHGU (xth). Así se puede releer la misma muestra sin perderla.
ssize_t read_sample(Demuxer* d, uint8_t* out, size_t capacity) {
    std::lock_guard lock(d->m);
    d->fill();
    static int rn = 0;
    if (rn++ < 10) printf("[movie] read_sample: have=%d size=%zu cap=%zu\n", static_cast<int>(d->have),
                          d->have ? d->sample.size() : 0, capacity);
    if (!d->have) return -1;
    if (d->sample.size() > capacity) {
        // No cabe en el buffer del llamador. Se descarta y se avanza igualmente: dejarla
        // puesta hacía que next_track devolviera siempre la misma y el extractor se
        // quedaba pidiéndola para siempre.
        static int toobig = 0;
        if (toobig++ < 10)
            printf("[movie] muestra de %zu bytes no cabe en %zu: se descarta\n",
                   d->sample.size(), capacity);
        av_packet_unref(d->pkt);
        d->have = false;
        d->sample.clear();
        return -1;
    }
    memcpy(out, d->sample.data(), d->sample.size());
    const ssize_t n = static_cast<ssize_t>(d->sample.size());
    // Este juego lee la muestra y vuelve a preguntar por la siguiente sin llamar a
    // advance() (MHGU sí lo llama: de ahí la diferencia con el port de xth). Si no se
    // suelta aquí, next_track devuelve siempre la misma muestra y el decoder sólo ve el
    // primer paquete. advance() sigue valiendo para quien lo use: sin paquete no hace nada.
    av_packet_unref(d->pkt);
    d->have = false;
    d->sample.clear();
    return n;
}

bool advance(Demuxer* d) {
    std::lock_guard lock(d->m);
    if (d->have) {
        av_packet_unref(d->pkt);
        d->have = false;
    }
    d->fill();
    return d->have;
}

bool seek(Demuxer* d, int64_t time_us, bool forward) {
    std::lock_guard lock(d->m);
    if (d->have) {
        av_packet_unref(d->pkt);
        d->have = false;
    }
    d->eof = false;
    d->drop_queues();
    return av_seek_frame(d->fmt, -1, time_us, forward ? 0 : AVSEEK_FLAG_BACKWARD) >= 0;
}

int64_t duration_us(Demuxer* d) {
    int64_t end = 0;
    for (int i = 0; i < d->ntracks; i++) {
        AVStream* s = d->fmt->streams[d->map[i]];
        int64_t dur = s->duration != AV_NOPTS_VALUE ? av_rescale_q(s->duration, s->time_base, AVRational{1, 1000000})
                                                    : d->fmt->duration;
        end = std::max(end, dur);
    }
    return end;
}

struct SwVideo {
    AVCodecContext* ctx = nullptr;
    AVPacket* pkt = nullptr;
    AVFrame* frame = nullptr;
    int errors = 0;
};

// Arranca desde los AVCodecParameters de la pista: avcodec_parameters_to_context copia
// dimensiones, perfil y extradata tal como los dejó avformat al abrir el contenedor.
SwVideo* sw_open_par(const void* codecpar, const uint8_t* csd0, size_t n0, const uint8_t* csd1, size_t n1) {
    const auto* p = static_cast<const AVCodecParameters*>(codecpar);
    if (!p) return sw_open(csd0, n0, csd1, n1);
    const AVCodec* codec = avcodec_find_decoder(p->codec_id);
    if (!codec) {
        printf("[movie] ffmpeg: sin decoder para codec %d\n", static_cast<int>(p->codec_id));
        return sw_open(csd0, n0, csd1, n1);
    }
    auto* s = new SwVideo;
    s->ctx = avcodec_alloc_context3(codec);
    s->pkt = av_packet_alloc();
    s->frame = av_frame_alloc();
    if (!s->ctx || !s->pkt || !s->frame) {
        sw_close(s);
        return nullptr;
    }
    if (avcodec_parameters_to_context(s->ctx, p) < 0) {
        printf("[movie] ffmpeg: parameters_to_context falló\n");
        sw_close(s);
        return sw_open(csd0, n0, csd1, n1);
    }
    s->ctx->pkt_timebase = AVRational{1, 1000000};
    // Mismo ajuste que usa el port de MHGU (xth): 4 hilos y sin flags de baja latencia.
    // Con thread_count = 1 y LOW_DELAY este decoder no entregaba ningún fotograma.
    s->ctx->thread_count = 4;
    if (avcodec_open2(s->ctx, codec, nullptr) < 0) {
        printf("[movie] ffmpeg: avcodec_open2 falló (par)\n");
        sw_close(s);
        return nullptr;
    }
    printf("[movie] sw_open_par: %s extradata=%d ctx %dx%d\n", codec->name, s->ctx->extradata_size, s->ctx->width,
           s->ctx->height);
    fflush(stdout);
    return s;
}

void sw_close(SwVideo* s) {
    if (!s) return;
    if (s->ctx) avcodec_free_context(&s->ctx);
    if (s->pkt) av_packet_free(&s->pkt);
    if (s->frame) av_frame_free(&s->frame);
    delete s;
}

SwVideo* sw_open(const uint8_t* csd0, size_t n0, const uint8_t* csd1, size_t n1) {
    const AVCodec* codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    if (!codec) {
        printf("[movie] ffmpeg: sin decoder H.264\n");
        return nullptr;
    }
    auto* s = new SwVideo;
    s->ctx = avcodec_alloc_context3(codec);
    s->pkt = av_packet_alloc();
    s->frame = av_frame_alloc();
    if (!s->ctx || !s->pkt || !s->frame) {
        sw_close(s);
        return nullptr;
    }
    // Todo el camino va en Annex B: el demuxer convierte los prefijos de longitud del
    // MP4 a códigos de inicio, y csd-0/csd-1 ya vienen con su 00 00 00 01 delante. El
    // extradata se concatena tal cual (SPS+PPS); con avcC por un lado y Annex B por otro
    // el decoder rechaza los paquetes con AVERROR_INVALIDDATA.
    if (csd0 && n0) {
        const size_t total = n0 + ((csd1 && n1) ? n1 : 0);
        uint8_t* ex = static_cast<uint8_t*>(av_mallocz(total + AV_INPUT_BUFFER_PADDING_SIZE));
        if (!ex) {
            sw_close(s);
            return nullptr;
        }
        memcpy(ex, csd0, n0);
        if (csd1 && n1) memcpy(ex + n0, csd1, n1);
        s->ctx->extradata = ex;
        s->ctx->extradata_size = static_cast<int>(total);
        printf("[movie] extradata Annex B: %zu bytes (csd-0=%zu csd-1=%zu)\n", total, n0, n1);
        fflush(stdout);
    }
    s->ctx->pkt_timebase = AVRational{1, 1000000};
    s->ctx->thread_count = 1;
    s->ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    s->ctx->flags2 |= AV_CODEC_FLAG2_FAST;
    int r = avcodec_open2(s->ctx, codec, nullptr);
    if (r < 0) {
        printf("[movie] ffmpeg: avcodec_open2 falló (%d)\n", r);
        sw_close(s);
        return nullptr;
    }
    printf("[movie] sw_open ok: extradata=%d\n", s->ctx->extradata_size);
    fflush(stdout);
    return s;
}

static int vdbg_unused = 0;
void sw_flush(SwVideo* s) {
    if (s && s->ctx) avcodec_flush_buffers(s->ctx);
}

void sw_decode(SwVideo* s, const uint8_t* data, size_t size, int64_t pts_us, std::vector<SwFrame>* out) {
    if (!s || !s->ctx) return;
    int r;
    if (data) {
        s->pkt->data = const_cast<uint8_t*>(data);
        s->pkt->size = static_cast<int>(size);
        s->pkt->pts = pts_us;
        s->pkt->dts = pts_us;
        r = avcodec_send_packet(s->ctx, s->pkt);
        s->pkt->data = nullptr;
        s->pkt->size = 0;
    } else {
        r = avcodec_send_packet(s->ctx, nullptr);
    }
    static int vdbg = 0;
    if (vdbg++ < 8) {
        printf("[movie] video decode: send=%d size=%zu ctx=%dx%d\n", r, size, s->ctx->width, s->ctx->height);
        fflush(stdout);
    }
    if (r < 0 && r != AVERROR(EAGAIN) && r != AVERROR_EOF && s->errors++ < 8)
        printf("[movie] ffmpeg: send_packet %d\n", r);
    int got = 0;
    while (avcodec_receive_frame(s->ctx, s->frame) >= 0) {
        got++;
        if (vdbg < 12) {
            printf("[movie] video frame: %dx%d fmt=%d\n", s->frame->width, s->frame->height, s->frame->format);
            fflush(stdout);
        }
        AVFrame* f = s->frame;
        int w = f->width & ~1, h = f->height & ~1;
        bool nv12 = f->format == AV_PIX_FMT_NV12;
        bool i420 = f->format == AV_PIX_FMT_YUV420P || f->format == AV_PIX_FMT_YUVJ420P;
        if ((nv12 || i420) && w > 0 && h > 0) {
            SwFrame o;
            o.width = w;
            o.height = h;
            o.pts_us = f->pts != AV_NOPTS_VALUE ? f->pts : (f->best_effort_timestamp != AV_NOPTS_VALUE ? f->best_effort_timestamp : pts_us);
            o.nv12.resize(size_t(w) * h * 3 / 2);
            uint8_t* y = o.nv12.data();
            for (int row = 0; row < h; row++) memcpy(y + size_t(row) * w, f->data[0] + size_t(row) * f->linesize[0], w);
            uint8_t* uv = y + size_t(w) * h;
            for (int row = 0; row < h / 2; row++, uv += w) {
                if (nv12) {
                    memcpy(uv, f->data[1] + size_t(row) * f->linesize[1], w);
                } else {
                    const uint8_t* u = f->data[1] + size_t(row) * f->linesize[1];
                    const uint8_t* v = f->data[2] + size_t(row) * f->linesize[2];
                    for (int x = 0; x < w / 2; x++) uv[2 * x] = u[x], uv[2 * x + 1] = v[x];
                }
            }
            out->push_back(std::move(o));
        } else if (s->errors++ < 8) {
            printf("[movie] ffmpeg: formato de pixel %d no soportado\n", f->format);
        }
        av_frame_unref(f);
    }
}

// Audio AAC por software: mismo motivo que el vídeo (MediaCodec no da decoder de audio en
// OHOS) y el MP4 del juego trae la pista AAC junto al vídeo.
struct SwAudio {
    AVCodecContext* ctx = nullptr;
    AVPacket* pkt = nullptr;
    AVFrame* frame = nullptr;
    int errors = 0;
};

#endif  // MHRISE_FFMPEG

SwAudio* sw_audio_open(const uint8_t* csd0, size_t n0) {
    const AVCodec* codec = avcodec_find_decoder(AV_CODEC_ID_AAC);
    if (!codec) {
        printf("[movie] ffmpeg: sin decoder AAC\n");
        return nullptr;
    }
    SwAudio* s = new SwAudio();
    s->ctx = avcodec_alloc_context3(codec);
    if (!s->ctx) {
        delete s;
        return nullptr;
    }
    if (csd0 && n0) {
        s->ctx->extradata = static_cast<uint8_t*>(av_mallocz(n0 + AV_INPUT_BUFFER_PADDING_SIZE));
        if (s->ctx->extradata) {
            memcpy(s->ctx->extradata, csd0, n0);
            s->ctx->extradata_size = static_cast<int>(n0);
        }
    }
    s->ctx->pkt_timebase = AVRational{1, 1000000};
    s->ctx->thread_count = 1;
    if (avcodec_open2(s->ctx, codec, nullptr) < 0) {
        printf("[movie] ffmpeg: avcodec_open2 (AAC) falló\n");
        sw_audio_close(s);
        return nullptr;
    }
    s->pkt = av_packet_alloc();
    s->frame = av_frame_alloc();
    printf("[movie] decoder audio/aac por software (FFmpeg) %d Hz %d canales\n",
           s->ctx->sample_rate, s->ctx->ch_layout.nb_channels);
    fflush(stdout);
    return s;
}

SwAudio* sw_audio_open_par(const void* codecpar, const uint8_t* csd0, size_t n0) {
    const auto* p = static_cast<const AVCodecParameters*>(codecpar);
    if (!p) return sw_audio_open(csd0, n0);
    const AVCodec* codec = avcodec_find_decoder(p->codec_id);
    if (!codec) return sw_audio_open(csd0, n0);
    SwAudio* s = new SwAudio();
    s->ctx = avcodec_alloc_context3(codec);
    if (!s->ctx) {
        delete s;
        return nullptr;
    }
    if (avcodec_parameters_to_context(s->ctx, p) < 0) {
        sw_audio_close(s);
        return sw_audio_open(csd0, n0);
    }
    s->ctx->pkt_timebase = AVRational{1, 1000000};
    s->ctx->thread_count = 1;
    if (avcodec_open2(s->ctx, codec, nullptr) < 0) {
        printf("[movie] ffmpeg: avcodec_open2 (AAC par) falló\n");
        sw_audio_close(s);
        return nullptr;
    }
    s->pkt = av_packet_alloc();
    s->frame = av_frame_alloc();
    printf("[movie] sw_audio_open_par: %s %d Hz %d canales\n", codec->name, s->ctx->sample_rate,
           s->ctx->ch_layout.nb_channels);
    fflush(stdout);
    return s;
}

void sw_audio_close(SwAudio* s) {
    if (!s) return;
    if (s->ctx) avcodec_free_context(&s->ctx);
    if (s->pkt) av_packet_free(&s->pkt);
    if (s->frame) av_frame_free(&s->frame);
    delete s;
}

int sw_audio_sample_rate(SwAudio* s) { return s && s->ctx ? s->ctx->sample_rate : 0; }
int sw_audio_channels(SwAudio* s) { return s && s->ctx ? s->ctx->ch_layout.nb_channels : 0; }

void sw_audio_flush(SwAudio* s) {
    if (s && s->ctx) avcodec_flush_buffers(s->ctx);
}

// data == nullptr: vacía el decoder. Añade a `out` los PCM que salgan, con su pts.
void sw_audio_decode(SwAudio* s, const uint8_t* data, size_t size, int64_t pts_us,
                     std::vector<SwAudioFrame>* out) {
    if (!s || !s->ctx) return;
    int r;
    if (data) {
        s->pkt->data = const_cast<uint8_t*>(data);
        s->pkt->size = static_cast<int>(size);
        s->pkt->pts = pts_us;
        s->pkt->dts = pts_us;
        r = avcodec_send_packet(s->ctx, s->pkt);
        s->pkt->data = nullptr;
        s->pkt->size = 0;
    } else {
        r = avcodec_send_packet(s->ctx, nullptr);
    }
    static int dbg = 0;
    if (dbg++ < 6) {
        printf("[movie] audio decode: send=%d size=%zu pts=%lld\n", r, size, (long long)pts_us);
        fflush(stdout);
    }
    if (r < 0 && r != AVERROR(EAGAIN) && r != AVERROR_EOF && s->errors++ < 8)
        printf("[movie] ffmpeg-audio: send_packet %d\n", r);
    while (avcodec_receive_frame(s->ctx, s->frame) >= 0) {
        if (dbg < 10) {
            printf("[movie] audio frame: nb=%d ch=%d rate=%d fmt=%d\n", s->frame->nb_samples,
                   s->frame->ch_layout.nb_channels, s->frame->sample_rate, s->frame->format);
            fflush(stdout);
        }
        AVFrame* f = s->frame;
        const int ch = f->ch_layout.nb_channels;
        if (ch <= 0 || f->nb_samples <= 0) continue;
        const int fmt = f->format;
        const int bytes = av_get_bytes_per_sample(static_cast<AVSampleFormat>(fmt));
        if (bytes <= 0) continue;
        SwAudioFrame o;
        o.pts_us = f->pts != AV_NOPTS_VALUE ? f->pts : pts_us;
        o.channels = ch;
        o.sample_rate = f->sample_rate > 0 ? f->sample_rate : s->ctx->sample_rate;
        const size_t total = static_cast<size_t>(f->nb_samples) * static_cast<size_t>(ch) * static_cast<size_t>(bytes);
        o.pcm.resize(total);
        // Interleave: AVFrame trae un plano por canal (o uno entrelazado si es packed).
        if (av_sample_fmt_is_planar(static_cast<AVSampleFormat>(fmt))) {
            for (int c = 0; c < ch; c++) {
                const uint8_t* src = f->extended_data[c];
                for (int i = 0; i < f->nb_samples; i++)
                    memcpy(&o.pcm[(static_cast<size_t>(i) * ch + c) * bytes], src + static_cast<size_t>(i) * bytes,
                           static_cast<size_t>(bytes));
            }
        } else {
            memcpy(o.pcm.data(), f->extended_data[0], total);
        }
        out->push_back(std::move(o));
    }
}

}  // namespace movie_ff
