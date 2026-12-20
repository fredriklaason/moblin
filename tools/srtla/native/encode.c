#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <arpa/inet.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <x264.h>

static void check(int rc) {
    if (rc < 0) {
        fprintf(stderr, "Encoder error: %s\n", av_err2str(rc));
        exit(1);
    }
}

static void rate(x264_param_t *p, int kbps) {
    p->rc.i_bitrate = kbps;
    p->rc.i_vbv_max_bitrate = kbps;
    p->rc.i_vbv_buffer_size = kbps / 2;
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    int frames = atoi(argv[2]), maximum = atoi(argv[3]);
    AVFormatContext *in = NULL, *out = NULL;
    check(avformat_open_input(&in, argv[1], NULL, NULL));
    check(avformat_find_stream_info(in, NULL));
    AVStream *video = in->streams[0], *audio = in->streams[1];
    const AVCodec *codec = avcodec_find_decoder(video->codecpar->codec_id);
    AVCodecContext *decoder = avcodec_alloc_context3(codec);
    check(avcodec_parameters_to_context(decoder, video->codecpar));
    check(avcodec_open2(decoder, codec, NULL));
    check(avformat_alloc_output_context2(&out, NULL, "mpegts", NULL));
    AVStream *v = avformat_new_stream(out, NULL);
    v->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
    v->codecpar->codec_id = AV_CODEC_ID_H264;
    v->codecpar->width = decoder->width;
    v->codecpar->height = decoder->height;
    v->time_base = (AVRational){1,30};
    AVStream *a = avformat_new_stream(out, NULL);
    check(avcodec_parameters_copy(a->codecpar, audio->codecpar));
    a->time_base = audio->time_base;
    check(avio_open_dyn_buf(&out->pb));
    check(avformat_write_header(out, NULL));
    x264_param_t p;
    check(x264_param_default_preset(&p, "veryfast", "zerolatency"));
    p.i_csp = X264_CSP_I420;
    p.i_width = decoder->width;
    p.i_height = decoder->height;
    p.i_fps_num = p.i_timebase_den = 30;
    p.i_fps_den = p.i_timebase_num = 1;
    p.i_threads = 2;
    p.i_keyint_max = 30;
    p.i_scenecut_threshold = 0;
    p.rc.i_rc_method = X264_RC_ABR;
    rate(&p, maximum);
    x264_t *encoder = x264_encoder_open(&p);
    if (!encoder) return 1;
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    int last = maximum;
    for (int i = 0; i < frames; i++) {
        unsigned target;
        if (fread(&target, 4, 1, stdin) != 1) return 1;
        int kbps = ntohl(target);
        if (last != kbps) {
            rate(&p, kbps);
            check(x264_encoder_reconfig(encoder, &p));
            last = kbps;
        }
        int got = 0;
        while (!got || i == frames - 1) {
            int rc = av_read_frame(in, pkt);
            if (rc == AVERROR_EOF && got) break;
            check(rc);
            if (pkt->stream_index == 1) {
                av_packet_rescale_ts(pkt, audio->time_base, a->time_base);
                check(av_write_frame(out, pkt));
            } else {
                check(avcodec_send_packet(decoder, pkt));
                check(avcodec_receive_frame(decoder, frame));
                if (frame->format != AV_PIX_FMT_YUV420P) return 1;
                x264_picture_t pic, encoded;
                x264_picture_init(&pic);
                pic.i_pts = i;
                pic.img.i_csp = X264_CSP_I420;
                pic.img.i_plane = 3;
                for (int j = 0; j < 3; j++) {
                    pic.img.plane[j] = frame->data[j];
                    pic.img.i_stride[j] = frame->linesize[j];
                }
                x264_nal_t *nal;
                int count;
                int size = x264_encoder_encode(encoder, &nal, &count, &pic, &encoded);
                if (size <= 0) return 1;
                AVPacket packet = {0};
                packet.data = nal->p_payload;
                packet.size = size;
                packet.pts = packet.dts = av_rescale_q(pkt->pts, video->time_base, v->time_base);
                packet.duration = av_rescale_q(1, (AVRational){1,30}, v->time_base);
                packet.flags = encoded.b_keyframe ? AV_PKT_FLAG_KEY : 0;
                check(av_write_frame(out, &packet));
                av_frame_unref(frame);
                got = 1;
            }
            av_packet_unref(pkt);
        }
        if (i == frames - 1) check(av_write_trailer(out));
        uint8_t *bytes;
        int n = avio_close_dyn_buf(out->pb, &bytes);
        if (n <= 0 || n % 188) return 1;
        uint32_t length = htonl(n);
        if (fwrite(&length, 4, 1, stdout) != 1 || fwrite(bytes, n, 1, stdout) != 1) return 1;
        fflush(stdout);
        av_free(bytes);
        out->pb = NULL;
        if (i + 1 < frames) check(avio_open_dyn_buf(&out->pb));
    }
    x264_encoder_close(encoder);
    avcodec_free_context(&decoder);
    av_packet_free(&pkt);
    av_frame_free(&frame);
    avformat_free_context(out);
    avformat_close_input(&in);
}
