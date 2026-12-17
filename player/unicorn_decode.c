#include "unicorn_decode.h"
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <stdlib.h>
#include <stdio.h>
#include <math.h>

struct UVRDecoder {
    AVFormatContext *fmt;
    AVCodecContext *codec;
    AVFrame *frame;
    AVPacket *packet;
    struct SwsContext *sws;
    CVPixelBufferPoolRef pool;

    int stream;
    int eof;
    int pending;
    int width;
    int height;

    OSType pixelType;

    double origin;
    double fps;
    double nextPTS;
};

void uvr_close(UVRDecoder *d) {
    if (!d) return;

    if (d->pool)
        CVPixelBufferPoolRelease(d->pool);

    sws_freeContext(d->sws);
    av_packet_free(&d->packet);
    av_frame_free(&d->frame);
    avcodec_free_context(&d->codec);
    avformat_close_input(&d->fmt);

    free(d);
}

UVRDecoder *uvr_open(const char *path, int force) {
    UVRDecoder *d = calloc(1, sizeof(*d));

    if (!d) return NULL;

    if (avformat_open_input(&d->fmt, path, NULL, NULL) < 0)
        goto fail;

    if (avformat_find_stream_info(d->fmt, NULL) < 0)
        goto fail;

    d->stream = av_find_best_stream(
        d->fmt, AVMEDIA_TYPE_VIDEO,
        -1, -1, NULL, 0
    );

    if (d->stream < 0) goto fail;

    AVStream *st = d->fmt->streams[d->stream];

    enum AVCodecID id = st->codecpar->codec_id;

    int needsSoftware =
        id == AV_CODEC_ID_AV1 ||
        (id == AV_CODEC_ID_H264 &&
         (st->codecpar->width > 4096 ||
          st->codecpar->height > 4096));

    if (!force && !needsSoftware) {
        uvr_close(d);
        return NULL;
    }

    const AVCodec *decoder = NULL;

    if (id == AV_CODEC_ID_AV1)
        decoder = avcodec_find_decoder_by_name("libdav1d");

    if (!decoder)
        decoder = avcodec_find_decoder(id);

    if (!decoder) goto fail;

    d->codec = avcodec_alloc_context3(decoder);

    if (!d->codec) goto fail;

    if (avcodec_parameters_to_context(
        d->codec, st->codecpar
    ) < 0) goto fail;

    d->codec->thread_count = 6;
    d->codec->pkt_timebase = st->time_base;

    if (avcodec_open2(d->codec, decoder, NULL) < 0)
        goto fail;

    d->frame = av_frame_alloc();
    d->packet = av_packet_alloc();

    if (!d->frame || !d->packet)
        goto fail;

    AVRational rate = av_guess_frame_rate(
        d->fmt, st, NULL
    );

    d->fps = av_q2d(rate);

    if (!isfinite(d->fps) || d->fps <= 0)
        d->fps = 60.0;

    d->origin =
        d->fmt->start_time != AV_NOPTS_VALUE
        ? (double)d->fmt->start_time / AV_TIME_BASE
        : st->start_time != AV_NOPTS_VALUE
          ? st->start_time * av_q2d(st->time_base)
          : 0.0;

    fprintf(stderr,
        "[libav] opened %s %dx%d %.3f fps\n",
        decoder->name,
        d->codec->width,
        d->codec->height,
        d->fps
    );

    return d;

fail:
    fprintf(stderr, "[libav] open failed\n");
    uvr_close(d);
    return NULL;
}

int uvr_seek(UVRDecoder *d, double seconds) {
    if (!d || !isfinite(seconds))
        return -1;

    AVStream *st = d->fmt->streams[d->stream];

    int64_t timestamp = llround(
        (seconds + d->origin) /
        av_q2d(st->time_base)
    );

    int r = av_seek_frame(
        d->fmt, d->stream,
        timestamp, AVSEEK_FLAG_BACKWARD
    );

    if (r >= 0) {
        avcodec_flush_buffers(d->codec);

        av_packet_unref(d->packet);
        av_frame_unref(d->frame);

        d->pending = 0;
        d->eof = 0;
        d->nextPTS = seconds;
    }

    return r;
}

static int prepare_pool(
    UVRDecoder *d, int w, int h, OSType type
) {
    if (d->pool && d->width == w &&
        d->height == h && d->pixelType == type)
        return 0;

    if (d->pool) {
        CVPixelBufferPoolRelease(d->pool);
        d->pool = NULL;
    }

    CFMutableDictionaryRef attrs =
        CFDictionaryCreateMutable(
            NULL, 0,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks
        );

    if (!attrs) return -1;

    int32_t pixel = (int32_t)type;

    CFNumberRef wn = CFNumberCreate(
        NULL, kCFNumberIntType, &w
    );

    CFNumberRef hn = CFNumberCreate(
        NULL, kCFNumberIntType, &h
    );

    CFNumberRef pn = CFNumberCreate(
        NULL, kCFNumberSInt32Type, &pixel
    );

    CFDictionaryRef surface = CFDictionaryCreate(
        NULL, NULL, NULL, 0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );

    CFDictionarySetValue(
        attrs, kCVPixelBufferWidthKey, wn
    );

    CFDictionarySetValue(
        attrs, kCVPixelBufferHeightKey, hn
    );

    CFDictionarySetValue(
        attrs, kCVPixelBufferPixelFormatTypeKey, pn
    );

    CFDictionarySetValue(
        attrs,
        kCVPixelBufferMetalCompatibilityKey,
        kCFBooleanTrue
    );

    CFDictionarySetValue(
        attrs,
        kCVPixelBufferIOSurfacePropertiesKey,
        surface
    );

    CVReturn r = CVPixelBufferPoolCreate(
        NULL, NULL, attrs, &d->pool
    );

    CFRelease(wn);
    CFRelease(hn);
    CFRelease(pn);
    CFRelease(surface);
    CFRelease(attrs);

    if (r != kCVReturnSuccess)
        return -1;

    d->width = w;
    d->height = h;
    d->pixelType = type;

    return 0;
}

static CVPixelBufferRef convert_frame(
    UVRDecoder *d
) {
    AVFrame *f = d->frame;

    const AVPixFmtDescriptor *desc =
        av_pix_fmt_desc_get(f->format);

    int tenBit =
        desc && desc->comp[0].depth > 8;

    int full = f->color_range == AVCOL_RANGE_JPEG;

    OSType type = tenBit
        ? (full
           ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
           : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        : (full
           ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
           : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);

    enum AVPixelFormat output = tenBit
        ? AV_PIX_FMT_P010LE
        : AV_PIX_FMT_NV12;

    if (prepare_pool(d, f->width, f->height, type) < 0)
        return NULL;

    d->sws = sws_getCachedContext(
        d->sws,
        f->width, f->height, f->format,
        f->width, f->height, output,
        SWS_FAST_BILINEAR,
        NULL, NULL, NULL
    );

    if (!d->sws) return NULL;

    CVPixelBufferRef pb = NULL;

    if (CVPixelBufferPoolCreatePixelBuffer(
        NULL, d->pool, &pb
    ) != kCVReturnSuccess)
        return NULL;

    if (CVPixelBufferLockBaseAddress(pb, 0)
        != kCVReturnSuccess) {
        CVPixelBufferRelease(pb);
        return NULL;
    }

    uint8_t *dst[4] = {
        CVPixelBufferGetBaseAddressOfPlane(pb, 0),
        CVPixelBufferGetBaseAddressOfPlane(pb, 1),
        NULL, NULL
    };

    int stride[4] = {
        (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
        (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
        0, 0
    };

    int r = sws_scale(
        d->sws,
        (const uint8_t *const *)f->data,
        f->linesize, 0, f->height,
        dst, stride
    );

    CVPixelBufferUnlockBaseAddress(pb, 0);

    if (r <= 0) {
        CVPixelBufferRelease(pb);
        return NULL;
    }

    CVBufferSetAttachment(
        pb,
        kCVImageBufferYCbCrMatrixKey,
        f->colorspace == AVCOL_SPC_BT2020_NCL
        ? kCVImageBufferYCbCrMatrix_ITU_R_2020
        : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate
    );

    return pb;
}

CVPixelBufferRef uvr_next(
    UVRDecoder *d, double *pts
) {
    if (!d) return NULL;

    for (;;) {
        int r = avcodec_receive_frame(
            d->codec, d->frame
        );

        if (r == 0) {
            AVStream *st =
                d->fmt->streams[d->stream];

            int64_t ts =
                d->frame->best_effort_timestamp;

            *pts = ts != AV_NOPTS_VALUE
                ? ts * av_q2d(st->time_base)
                    - d->origin
                : d->nextPTS;

            d->nextPTS = *pts + 1.0 / d->fps;

            CVPixelBufferRef pb = convert_frame(d);

            av_frame_unref(d->frame);

            return pb;
        }

        if (r == AVERROR_EOF)
            return NULL;

        if (r != AVERROR(EAGAIN)) {
            fprintf(stderr,
                "[libav] receive error %d\n", r);
            return NULL;
        }

        if (!d->pending && !d->eof) {
            for (;;) {
                r = av_read_frame(
                    d->fmt, d->packet
                );

                if (r < 0) {
                    d->eof = 1;
                    break;
                }

                if (d->packet->stream_index ==
                    d->stream) {
                    d->pending = 1;
                    break;
                }

                av_packet_unref(d->packet);
            }
        }

        r = avcodec_send_packet(
            d->codec,
            d->pending ? d->packet : NULL
        );

        if (r == AVERROR(EAGAIN))
            continue;

        if (d->pending) {
            av_packet_unref(d->packet);
            d->pending = 0;
        }

        if (r < 0)
            return NULL;
    }
}
