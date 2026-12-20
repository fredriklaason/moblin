#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/pixdesc.h>

#define THUMB_W 32
#define THUMB_H 18

typedef struct {
    AVCodecContext *codec;
    AVRational time_base;
    int type;
    int64_t next_pts;
    int has_thumb;
    uint8_t thumb[THUMB_W * THUMB_H];
} Decoder;

static int read_stdin(void *opaque, uint8_t *buf, int size) {
    (void)opaque;
    for (;;) {
        ssize_t n = read(0, buf, size);
        if (n > 0) return (int)n;
        if (n == 0) return AVERROR_EOF;
        if (errno != EINTR) return AVERROR(errno);
    }
}

static int64_t to_us(int64_t value, AVRational time_base) {
    if (value == AV_NOPTS_VALUE) return -1;
    return av_rescale_q(value, time_base, (AVRational){1, 1000000});
}

static void emit_error(Decoder *d, int64_t pts) {
    printf("error,%lld,-1,%d,2\n", (long long)to_us(pts, d->time_base), d->type == AVMEDIA_TYPE_VIDEO ? 1 : 2);
}

static double thumb_delta(Decoder *d, const AVFrame *frame) {
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(frame->format);
    if (!desc || (desc->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL)) || desc->comp[0].depth != 8 ||
        desc->comp[0].step != 1 || frame->width < THUMB_W || frame->height < THUMB_H) {
        d->has_thumb = 0;
        return -1;
    }
    uint8_t thumb[THUMB_W * THUMB_H];
    for (int ty = 0; ty < THUMB_H; ty++) {
        int y0 = ty * frame->height / THUMB_H, y1 = (ty + 1) * frame->height / THUMB_H;
        for (int tx = 0; tx < THUMB_W; tx++) {
            int x0 = tx * frame->width / THUMB_W, x1 = (tx + 1) * frame->width / THUMB_W;
            uint64_t sum = 0;
            for (int y = y0; y < y1; y += 2) {
                const uint8_t *row = frame->data[0] + (ptrdiff_t)y * frame->linesize[0];
                for (int x = x0; x < x1; x += 2) sum += row[x];
            }
            int count = ((y1 - y0 + 1) / 2) * ((x1 - x0 + 1) / 2);
            thumb[ty * THUMB_W + tx] = (uint8_t)(sum / count);
        }
    }
    double delta = -1;
    if (d->has_thumb) {
        uint64_t total = 0;
        for (int i = 0; i < THUMB_W * THUMB_H; i++) total += abs(thumb[i] - d->thumb[i]);
        delta = (double)total / (THUMB_W * THUMB_H);
    }
    memcpy(d->thumb, thumb, sizeof thumb);
    d->has_thumb = 1;
    return delta;
}

static double sample_at(const AVFrame *frame, int channel, int index, int channels) {
    int planar = av_sample_fmt_is_planar(frame->format);
    int plane = planar ? channel : 0;
    int offset = planar ? index : index * channels + channel;
    const uint8_t *data = frame->extended_data[plane];
    switch (av_get_packed_sample_fmt(frame->format)) {
    case AV_SAMPLE_FMT_FLT: return ((const float *)data)[offset] * 32768.0;
    case AV_SAMPLE_FMT_DBL: return ((const double *)data)[offset] * 32768.0;
    case AV_SAMPLE_FMT_S16: return ((const int16_t *)data)[offset];
    case AV_SAMPLE_FMT_S32: return ((const int32_t *)data)[offset] / 65536.0;
    case AV_SAMPLE_FMT_U8: return (data[offset] - 128) * 256.0;
    default: return NAN;
    }
}

static double audio_rms(const AVFrame *frame) {
    int channels = frame->ch_layout.nb_channels;
    if (channels <= 0 || frame->nb_samples <= 0) return -1;
    double sum = 0;
    for (int i = 0; i < frame->nb_samples; i++) {
        double mono = 0;
        for (int c = 0; c < channels; c++) mono += sample_at(frame, c, i, channels);
        mono /= channels;
        sum += mono * mono;
    }
    double rms = sqrt(sum / frame->nb_samples);
    if (isnan(rms)) return -1;
    return rms > 32768 ? 32768 : rms;
}

static void emit_frame(Decoder *d, AVFrame *frame) {
    int corrupt = frame->decode_error_flags || (frame->flags & AV_FRAME_FLAG_CORRUPT) ||
                  ((intptr_t)frame->opaque & AV_PKT_FLAG_CORRUPT);
    int64_t pts = frame->pts != AV_NOPTS_VALUE ? frame->pts : frame->pkt_dts;
    if (d->type == AVMEDIA_TYPE_VIDEO) {
        int64_t duration = -1;
        if (frame->duration > 0)
            duration = to_us(frame->duration, d->time_base);
        else if (d->codec->framerate.num > 0 && d->codec->framerate.den > 0)
            duration = av_rescale(1000000, d->codec->framerate.den, d->codec->framerate.num);
        double value = thumb_delta(d, frame);
        int flags = ((frame->flags & AV_FRAME_FLAG_KEY) ? 1 : 0) | (corrupt ? 2 : 0);
        printf("video,%lld,%lld,%.3f,%d\n", (long long)to_us(pts, d->time_base), (long long)duration, value, flags);
    } else {
        int64_t duration = frame->sample_rate > 0 ? av_rescale(frame->nb_samples, 1000000, frame->sample_rate) : -1;
        int64_t us = to_us(pts, d->time_base);
        if (us < 0 && d->next_pts >= 0) us = d->next_pts;
        d->next_pts = us >= 0 && duration >= 0 ? us + duration : -1;
        printf("audio,%lld,%lld,%.1f,%d\n", (long long)us, (long long)duration, audio_rms(frame), corrupt ? 2 : 0);
    }
}

static void drain(Decoder *d, AVFrame *frame) {
    for (;;) {
        int rc = avcodec_receive_frame(d->codec, frame);
        if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF) return;
        if (rc < 0) {
            emit_error(d, AV_NOPTS_VALUE);
            return;
        }
        emit_frame(d, frame);
        av_frame_unref(frame);
    }
}

static Decoder *open_decoder(AVStream *st) {
    int type = st->codecpar->codec_type;
    if (type != AVMEDIA_TYPE_VIDEO && type != AVMEDIA_TYPE_AUDIO) return NULL;
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) return NULL;
    Decoder *d = calloc(1, sizeof *d);
    if (!d) exit(1);
    d->codec = avcodec_alloc_context3(codec);
    if (!d->codec || avcodec_parameters_to_context(d->codec, st->codecpar) < 0) exit(1);
    d->codec->pkt_timebase = st->time_base;
    d->codec->thread_count = 1;
    d->codec->flags |= AV_CODEC_FLAG_LOW_DELAY | AV_CODEC_FLAG_OUTPUT_CORRUPT | AV_CODEC_FLAG_COPY_OPAQUE;
    if (avcodec_open2(d->codec, codec, NULL) < 0) {
        avcodec_free_context(&d->codec);
        free(d);
        return NULL;
    }
    d->time_base = st->time_base;
    d->type = type;
    d->next_pts = -1;
    return d;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    av_log_set_level(AV_LOG_QUIET);
    int buffer_size = 188 * 7;
    uint8_t *buffer = av_malloc(buffer_size);
    if (!buffer) return 1;
    AVIOContext *io = avio_alloc_context(buffer, buffer_size, 0, NULL, read_stdin, NULL, NULL);
    if (!io) return 1;
    io->seekable = 0;
    AVFormatContext *fmt = avformat_alloc_context();
    if (!fmt) return 1;
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_NOPARSE | AVFMT_FLAG_NOBUFFER;
    AVDictionary *options = NULL;
    av_dict_set(&options, "probesize", "32", 0);
    av_dict_set(&options, "analyzeduration", "0", 0);
    if (avformat_open_input(&fmt, NULL, av_find_input_format("mpegts"), &options) < 0) return 1;
    av_dict_free(&options);
    Decoder **decoders = NULL;
    unsigned known = 0;
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    if (!pkt || !frame) return 1;
    for (;;) {
        int rc = av_read_frame(fmt, pkt);
        if (rc == AVERROR(EAGAIN)) continue;
        if (rc < 0) break;
        if (fmt->nb_streams > known) {
            Decoder **grown = realloc(decoders, fmt->nb_streams * sizeof *decoders);
            if (!grown) return 1;
            decoders = grown;
            for (unsigned i = known; i < fmt->nb_streams; i++) decoders[i] = open_decoder(fmt->streams[i]);
            known = fmt->nb_streams;
        }
        Decoder *d = decoders[pkt->stream_index];
        if (d) {
            if (pkt->flags & AV_PKT_FLAG_CORRUPT) emit_error(d, pkt->pts);
            pkt->opaque = (void *)(intptr_t)pkt->flags;
            rc = avcodec_send_packet(d->codec, pkt);
            if (rc == AVERROR(EAGAIN)) {
                drain(d, frame);
                rc = avcodec_send_packet(d->codec, pkt);
            }
            if (rc < 0) emit_error(d, pkt->pts);
            drain(d, frame);
        }
        av_packet_unref(pkt);
    }
    for (unsigned i = 0; i < known; i++) {
        if (!decoders[i]) continue;
        avcodec_send_packet(decoders[i]->codec, NULL);
        drain(decoders[i], frame);
        avcodec_free_context(&decoders[i]->codec);
        free(decoders[i]);
    }
    free(decoders);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    avformat_close_input(&fmt);
    av_freep(&io->buffer);
    avio_context_free(&io);
    return 0;
}
