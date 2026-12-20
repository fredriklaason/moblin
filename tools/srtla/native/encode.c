#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <x264.h>
#include <VideoToolbox/VideoToolbox.h>

#define TIERS 3
#define AUDIO_ONLY 3
#define KEYFRAME_REQUEST 0x80000000u
#define KEYFRAME_REPORT 0x40000000u
#define TIER_MASK 0x3f

static const int steps[TIERS] = {1, 2, 6};

typedef struct {
    uint8_t *data;
    int size, capacity, keyframe, frames;
    OSStatus status;
} Output;

typedef struct {
    x264_t *encoder;
    x264_param_t param;
    struct SwsContext *scaler;
    AVFrame *picture;
    int kbps;
    int64_t pts;
    int width, height, step;
    VTCompressionSessionRef session;
    Output output;
} Tier;

static int hardware;
static int keyframe_seconds = 1;

static void check(int rc) {
    if (rc < 0) {
        fprintf(stderr, "Encoder error: %s\n", av_err2str(rc));
        exit(1);
    }
}

static void fail(const char *message) {
    fprintf(stderr, "Encoder error: %s\n", message);
    exit(1);
}

static void rate(x264_param_t *p, int kbps) {
    p->rc.i_bitrate = kbps;
    p->rc.i_vbv_max_bitrate = kbps;
    p->rc.i_vbv_buffer_size = kbps / 2;
}

static void setup_tier(Tier *t, int index, AVCodecContext *decoder) {
    int width = index ? (decoder->width >> index) & ~1 : decoder->width;
    int height = index ? (decoder->height >> index) & ~1 : decoder->height;
    t->width = width;
    t->height = height;
    t->step = steps[index];
    if (hardware) {
        t->scaler = sws_getContext(decoder->width, decoder->height, AV_PIX_FMT_YUV420P, width, height,
                                   AV_PIX_FMT_NV12, SWS_BILINEAR, NULL, NULL, NULL);
        if (!t->scaler) fail("scaler");
        return;
    }
    x264_param_t *p = &t->param;
    if (x264_param_default_preset(p, "veryfast", "zerolatency") < 0) fail("x264 preset");
    p->i_csp = X264_CSP_I420;
    p->i_width = width;
    p->i_height = height;
    p->i_fps_num = 30;
    p->i_fps_den = steps[index];
    p->i_timebase_num = steps[index];
    p->i_timebase_den = 30;
    p->b_vfr_input = 0;
    p->i_threads = 2;
    p->i_keyint_max = 30 * keyframe_seconds / steps[index];
    p->i_scenecut_threshold = 0;
    p->rc.i_rc_method = X264_RC_ABR;
    p->rc.f_vbv_buffer_init = 0.5;
    if (index) {
        t->scaler = sws_getContext(decoder->width, decoder->height, AV_PIX_FMT_YUV420P,
                                   width, height, AV_PIX_FMT_YUV420P, SWS_BILINEAR, NULL, NULL, NULL);
        t->picture = av_frame_alloc();
        if (!t->scaler || !t->picture) fail("scaler");
        t->picture->format = AV_PIX_FMT_YUV420P;
        t->picture->width = width;
        t->picture->height = height;
        check(av_frame_get_buffer(t->picture, 0));
    }
}

static void open_tier(Tier *t, int kbps) {
    if (t->encoder) x264_encoder_close(t->encoder);
    rate(&t->param, kbps);
    t->kbps = kbps;
    t->pts = 0;
    t->encoder = x264_encoder_open(&t->param);
    if (!t->encoder) fail("x264 open");
}


static void append(Output *o, const void *bytes, size_t n) {
    if (o->size + (int)n > o->capacity) {
        o->capacity = (o->size + (int)n) * 2;
        o->data = realloc(o->data, o->capacity);
        if (!o->data) fail("out of memory");
    }
    memcpy(o->data + o->size, bytes, n);
    o->size += (int)n;
}

static const uint8_t start_code[4] = {0, 0, 0, 1};

static void vt_output(void *context, void *frame, OSStatus status, VTEncodeInfoFlags flags,
                      CMSampleBufferRef sample) {
    (void)frame;
    Output *o = context;
    if (status != noErr || (flags & kVTEncodeInfo_FrameDropped) || !sample) {
        o->status = status != noErr ? status : -1;
        return;
    }
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    int keyframe = 1;
    if (attachments && CFArrayGetCount(attachments)) {
        CFDictionaryRef a = CFArrayGetValueAtIndex(attachments, 0);
        CFBooleanRef notSync = CFDictionaryGetValue(a, kCMSampleAttachmentKey_NotSync);
        keyframe = !(notSync && CFBooleanGetValue(notSync));
    }
    int nalLength = 4;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    size_t sets = 0;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL, &sets, &nalLength) != noErr)
        fail("VideoToolbox parameter sets");
    if (keyframe) {
        for (size_t i = 0; i < sets; i++) {
            const uint8_t *set;
            size_t n;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &set, &n, NULL, NULL) != noErr)
                fail("VideoToolbox parameter set");
            append(o, start_code, 4);
            append(o, set, n);
        }
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t total;
    char *bytes;
    CMBlockBufferRef contiguous = NULL;
    if (!CMBlockBufferIsRangeContiguous(block, 0, 0)) {
        if (CMBlockBufferCreateContiguous(NULL, block, NULL, NULL, 0, 0, 0, &contiguous) != noErr)
            fail("VideoToolbox block");
        block = contiguous;
    }
    if (CMBlockBufferGetDataPointer(block, 0, NULL, &total, &bytes) != noErr) fail("VideoToolbox data");
    for (size_t at = 0; at + nalLength <= total;) {
        size_t n = 0;
        for (int i = 0; i < nalLength; i++) n = n << 8 | (uint8_t)bytes[at + i];
        at += nalLength;
        if (at + n > total) fail("VideoToolbox NAL length");
        append(o, start_code, 4);
        append(o, bytes + at, n);
        at += n;
    }
    if (contiguous) CFRelease(contiguous);
    o->keyframe = keyframe;
    o->frames++;
}

static void vt_set(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value) {
    OSStatus status = VTSessionSetProperty(s, key, value);
    if (status != noErr) {
        fprintf(stderr, "Encoder error: VideoToolbox property %s: %d\n",
                CFStringGetCStringPtr(key, kCFStringEncodingUTF8), (int)status);
        exit(1);
    }
}

static void vt_set_number(VTCompressionSessionRef s, CFStringRef key, CFNumberType type, const void *value) {
    CFNumberRef number = CFNumberCreate(NULL, type, value);
    vt_set(s, key, number);
    CFRelease(number);
}

static void vt_rate(Tier *t, int kbps) {
    int bps = kbps * 1000;
    vt_set_number(t->session, kVTCompressionPropertyKey_AverageBitRate, kCFNumberIntType, &bps);
    double bytes = bps * 1.2 / 8, seconds = 1;
    CFNumberRef limits[2] = {CFNumberCreate(NULL, kCFNumberDoubleType, &bytes),
                             CFNumberCreate(NULL, kCFNumberDoubleType, &seconds)};
    CFArrayRef array = CFArrayCreate(NULL, (const void **)limits, 2, &kCFTypeArrayCallBacks);
    vt_set(t->session, kVTCompressionPropertyKey_DataRateLimits, array);
    CFRelease(array);
    CFRelease(limits[0]);
    CFRelease(limits[1]);
    t->kbps = kbps;
}

static void vt_open(Tier *t, int kbps) {
    if (t->session) {
        VTCompressionSessionInvalidate(t->session);
        CFRelease(t->session);
        t->session = NULL;
    }
    const void *keys[] = {kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder};
    const void *values[] = {kCFBooleanTrue};
    CFDictionaryRef spec = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    OSStatus status = VTCompressionSessionCreate(NULL, t->width, t->height, kCMVideoCodecType_H264, spec, NULL,
                                                 NULL, vt_output, &t->output, &t->session);
    CFRelease(spec);
    if (status != noErr) {
        fprintf(stderr, "Encoder error: no hardware H.264 encoder for %dx%d: %d\n", t->width, t->height,
                (int)status);
        exit(1);
    }
    CFBooleanRef used = NULL;
    if (VTSessionCopyProperty(t->session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL,
                              &used) != noErr || used != kCFBooleanTrue)
        fail("VideoToolbox did not confirm a hardware encoder");
    CFRelease(used);
    CFStringRef id = NULL;
    char name[256] = "unknown";
    if (VTSessionCopyProperty(t->session, kVTCompressionPropertyKey_EncoderID, NULL, &id) == noErr && id) {
        CFStringGetCString(id, name, sizeof(name), kCFStringEncodingUTF8);
        CFRelease(id);
    }
    fprintf(stderr, "Encoder: videotoolbox hardware=1 %s %dx%d\n", name, t->width, t->height);
    vt_set(t->session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    vt_set(t->session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    vt_set(t->session, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC);
    vt_set(t->session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    int fps = 30 / t->step, interval = 30 * keyframe_seconds / t->step;
    vt_set_number(t->session, kVTCompressionPropertyKey_ExpectedFrameRate, kCFNumberIntType, &fps);
    vt_set_number(t->session, kVTCompressionPropertyKey_MaxKeyFrameInterval, kCFNumberIntType, &interval);
    vt_set_number(t->session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, kCFNumberIntType,
                  &keyframe_seconds);
    vt_rate(t, kbps);
    if (VTCompressionSessionPrepareToEncodeFrames(t->session) != noErr) fail("VideoToolbox prepare");
    t->pts = 0;
}

static void vt_encode(Tier *t, AVFrame *frame, int idr, int force, int kbps) {
    if (idr) {
        vt_open(t, kbps);
    } else if (t->kbps != kbps) {
        vt_rate(t, kbps);
    }
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreate(NULL, t->width, t->height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL,
                            &buffer) != kCVReturnSuccess)
        fail("pixel buffer");
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) fail("pixel buffer lock");
    uint8_t *planes[4] = {CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                          CVPixelBufferGetBaseAddressOfPlane(buffer, 1)};
    int strides[4] = {(int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                      (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)};
    sws_scale(t->scaler, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, planes, strides);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CFDictionaryRef options = NULL;
    if (idr || force) {
        const void *keys[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
        const void *values[] = {kCFBooleanTrue};
        options = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                     &kCFTypeDictionaryValueCallBacks);
    }
    t->output.size = 0;
    t->output.frames = 0;
    t->output.status = noErr;
    CMTime pts = CMTimeMake(t->pts++ * t->step, 30);
    OSStatus status = VTCompressionSessionEncodeFrame(t->session, buffer, pts, CMTimeMake(t->step, 30), options,
                                                      NULL, NULL);
    if (options) CFRelease(options);
    CVPixelBufferRelease(buffer);
    if (status != noErr) fail("VideoToolbox encode");
    if (VTCompressionSessionCompleteFrames(t->session, kCMTimeInvalid) != noErr) fail("VideoToolbox complete");
    if (t->output.status != noErr) {
        fprintf(stderr, "Encoder error: VideoToolbox frame %lld failed or dropped: %d\n", (long long)t->pts - 1,
                (int)t->output.status);
        exit(1);
    }
    if (t->output.frames != 1 || !t->output.size) fail("VideoToolbox produced no frame");
    if ((idr || force) && !t->output.keyframe) fail("VideoToolbox ignored keyframe request");
}

static int encode(AVFormatContext *out, AVStream *v, Tier *t, AVFrame *frame, int64_t pts,
                  int duration, int idr, int force, int kbps) {
    if (hardware) {
        vt_encode(t, frame, idr, force, kbps);
        AVPacket packet = {0};
        packet.data = t->output.data;
        packet.size = t->output.size;
        packet.pts = packet.dts = pts;
        packet.duration = av_rescale_q(duration, (AVRational){1, 30}, v->time_base);
        packet.flags = t->output.keyframe ? AV_PKT_FLAG_KEY : 0;
        packet.stream_index = v->index;
        check(av_write_frame(out, &packet));
        return t->output.keyframe;
    }
    if (idr) {
        open_tier(t, kbps);
    } else if (t->kbps != kbps) {
        rate(&t->param, kbps);
        if (x264_encoder_reconfig(t->encoder, &t->param) < 0) fail("x264 reconfig");
        t->kbps = kbps;
    }
    if (t->scaler) {
        check(av_frame_make_writable(t->picture));
        sws_scale(t->scaler, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height,
                  t->picture->data, t->picture->linesize);
        frame = t->picture;
    }
    x264_picture_t pic, encoded;
    x264_picture_init(&pic);
    pic.i_pts = t->pts++;
    pic.i_type = idr || force ? X264_TYPE_IDR : X264_TYPE_AUTO;
    pic.img.i_csp = X264_CSP_I420;
    pic.img.i_plane = 3;
    for (int j = 0; j < 3; j++) {
        pic.img.plane[j] = frame->data[j];
        pic.img.i_stride[j] = frame->linesize[j];
    }
    x264_nal_t *nal;
    int count;
    int size = x264_encoder_encode(t->encoder, &nal, &count, &pic, &encoded);
    if (size <= 0) fail("x264 produced no frame");
    if ((idr || force) && !encoded.b_keyframe) fail("x264 ignored IDR request");
    AVPacket packet = {0};
    packet.data = nal->p_payload;
    packet.size = size;
    packet.pts = packet.dts = pts;
    packet.duration = av_rescale_q(duration, (AVRational){1, 30}, v->time_base);
    packet.flags = encoded.b_keyframe ? AV_PKT_FLAG_KEY : 0;
    packet.stream_index = v->index;
    check(av_write_frame(out, &packet));
    return encoded.b_keyframe;
}

#define PCR_GAP (95 * 27000)

typedef struct {
    int64_t pcr;
    int cc;
} Clock;

static void observe(Clock *c, const uint8_t *p, int video) {
    int pid = (p[1] & 0x1f) << 8 | p[2], control = p[3] >> 4 & 3;
    if (pid != video) return;
    if (control & 1) c->cc = p[3] & 0xf;
    if (control & 2 && p[4] && p[5] & 0x10)
        c->pcr = ((int64_t)p[6] << 25 | p[7] << 17 | p[8] << 9 | p[9] << 1 | p[10] >> 7) * 300 +
                 ((p[10] & 1) << 8 | p[11]);
}

static void stamp(Clock *c, uint8_t *r, int video, int64_t pcr) {
    memset(r, 0xff, 188);
    r[0] = 0x47;
    r[1] = video >> 8;
    r[2] = video & 0xff;
    r[3] = 0x20 | c->cc;
    r[4] = 183;
    r[5] = 0x10;
    int64_t base = pcr / 300;
    r[6] = base >> 25;
    r[7] = base >> 17;
    r[8] = base >> 9;
    r[9] = base >> 1;
    r[10] = (base & 1) << 7 | 0x7e | (pcr % 300) >> 8;
    r[11] = pcr % 300;
    c->pcr = pcr;
}

int main(int argc, char **argv) {
    if (argc != 4 && argc != 5) return 2;
    int first = argc == 5 ? atoi(argv[4]) : 0;
    int frames = atoi(argv[2]);
    const char *interval = getenv("HARNESS_KEYFRAME_SECONDS");
    keyframe_seconds = interval && !strcmp(interval, "2") ? 2 : 1;
    const char *backend = getenv("HARNESS_VIDEO_ENCODER");
    if (backend && *backend && strcmp(backend, "x264")) {
        if (strcmp(backend, "videotoolbox")) fail("HARNESS_VIDEO_ENCODER must be x264 or videotoolbox");
        hardware = 1;
    }
    AVFormatContext *in = NULL, *out = NULL;
    check(avformat_open_input(&in, argv[1], NULL, NULL));
    check(avformat_find_stream_info(in, NULL));
    AVStream *video = in->streams[0], *audio = in->streams[1];
    const AVCodec *codec = avcodec_find_decoder(video->codecpar->codec_id);
    AVCodecContext *decoder = avcodec_alloc_context3(codec);
    check(avcodec_parameters_to_context(decoder, video->codecpar));
    check(avcodec_open2(decoder, codec, NULL));
    if (decoder->pix_fmt != AV_PIX_FMT_YUV420P) fail("source must be yuv420p");
    check(avformat_alloc_output_context2(&out, NULL, "mpegts", NULL));
    AVStream *v = avformat_new_stream(out, NULL);
    v->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
    v->codecpar->codec_id = AV_CODEC_ID_H264;
    v->codecpar->width = decoder->width;
    v->codecpar->height = decoder->height;
    v->time_base = (AVRational){1, 30};
    v->id = 0x100;
    AVStream *a = avformat_new_stream(out, NULL);
    check(avcodec_parameters_copy(a->codecpar, audio->codecpar));
    a->time_base = audio->time_base;
    a->id = 0x101;
    out->max_delay = 100000;
    out->output_ts_offset = 1000000;
    AVDictionary *options = NULL;
    av_dict_set(&options, "pcr_period", "80", 0);
    av_dict_set(&options, "pat_period", "1", 0);
    av_dict_set(&options, "sdt_period", "5", 0);
    av_dict_set(&options, "mpegts_copyts", "1", 0);
    check(avio_open_dyn_buf(&out->pb));
    check(avformat_write_header(out, &options));
    if (av_dict_count(options)) fail("unused muxer option");
    av_dict_free(&options);
    Tier tiers[TIERS] = {0};
    for (int t = 0; t < TIERS; t++) setup_tier(&tiers[t], t, decoder);
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    int64_t resume = av_rescale_q(first, (AVRational){1, 30}, video->time_base);
    if (first) check(av_seek_frame(in, video->index, resume, AVSEEK_FLAG_BACKWARD));
    int shown = -1, since = 0, pending = 0;
    int64_t delay = av_rescale(out->max_delay - out->output_ts_offset, 90000, AV_TIME_BASE);
    Clock clock = {-1, 15};
    for (int i = 0; i < frames; i++) {
        uint32_t command;
        if (fread(&command, 4, 1, stdin) != 1) return 1;
        command = ntohl(command);
        int report = (command & KEYFRAME_REPORT) != 0, keyframe = 0;
        if (command & KEYFRAME_REQUEST) pending = 1;
        int tier = command >> 24 & TIER_MASK, kbps = command & 0xffffff;
        if (tier > AUDIO_ONLY) fail("invalid tier");
        if (kbps < 8) kbps = 8;
        int got = 0;
        int64_t tick = 0;
        while (!got || i == frames - 1) {
            int rc = av_read_frame(in, pkt);
            if (rc == AVERROR_EOF && got) break;
            check(rc);
            if (pkt->stream_index == 1) {
                if (first && av_compare_ts(pkt->pts, audio->time_base, resume, video->time_base) < 0) {
                    av_packet_unref(pkt);
                    continue;
                }
                av_packet_rescale_ts(pkt, audio->time_base, a->time_base);
                pkt->stream_index = a->index;
                check(av_write_frame(out, pkt));
            } else if (pkt->stream_index == 0) {
                check(avcodec_send_packet(decoder, pkt));
                check(avcodec_receive_frame(decoder, frame));
                if (first && frame->best_effort_timestamp < resume) {
                    av_frame_unref(frame);
                    av_packet_unref(pkt);
                    continue;
                }
                got = 1;
                since++;
                tick = av_rescale_q(frame->best_effort_timestamp, video->time_base, v->time_base);
                if (tier != AUDIO_ONLY && (tier != shown || since >= steps[tier])) {
                    keyframe |= encode(out, v, &tiers[tier], frame, tick, steps[tier], tier != shown,
                                       pending, kbps);
                    pending = 0;
                    since = 0;
                }
                shown = tier == AUDIO_ONLY ? -1 : tier;
                av_frame_unref(frame);
            }
            av_packet_unref(pkt);
        }
        check(av_write_frame(out, NULL));
        if (i == frames - 1) check(av_write_trailer(out));
        uint8_t *bytes;
        int n = avio_close_dyn_buf(out->pb, &bytes);
        if (n < 0 || n % 188) return 1;
        for (int j = 0; j < n; j += 188) observe(&clock, bytes + j, v->id);
        uint8_t extra[188];
        int64_t pcr = (tick - delay) * 300;
        int added = pcr >= 0 && (clock.pcr < 0 || pcr - clock.pcr >= PCR_GAP) ? 188 : 0;
        if (added) stamp(&clock, extra, v->id, pcr);
        uint32_t length = htonl((uint32_t)(n + added) | (report && keyframe ? KEYFRAME_REQUEST : 0));
        if (fwrite(&length, 4, 1, stdout) != 1 || (n && fwrite(bytes, n, 1, stdout) != 1) ||
            (added && fwrite(extra, added, 1, stdout) != 1))
            return 1;
        fflush(stdout);
        av_free(bytes);
        out->pb = NULL;
        if (i + 1 < frames) check(avio_open_dyn_buf(&out->pb));
    }
    for (int t = 0; t < TIERS; t++) {
        if (tiers[t].encoder) x264_encoder_close(tiers[t].encoder);
        if (tiers[t].session) {
            VTCompressionSessionInvalidate(tiers[t].session);
            CFRelease(tiers[t].session);
        }
        free(tiers[t].output.data);
        sws_freeContext(tiers[t].scaler);
        av_frame_free(&tiers[t].picture);
    }
    avcodec_free_context(&decoder);
    av_packet_free(&pkt);
    av_frame_free(&frame);
    avformat_free_context(out);
    avformat_close_input(&in);
}
