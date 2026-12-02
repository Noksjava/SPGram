#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/display.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

enum { AUDIO_RATE = 24000, AUDIO_CHANNELS = 2, MAX_EDGE = 480 };

typedef struct {
    AVStream *stream;
    AVCodecContext *codec;
    struct SwsContext *scale;
    SwrContext *resample;
    double from, origin, next_pts;
    int width, height, rotation, input_width, input_height, input_format;
    int corrupt_packets;
    uint8_t *pixels, *rotated;
} Decode;

typedef struct {
    const char *path;
    const char *id;
    time_t seconds;
    long nanoseconds;
} Cancellation;

static int cancelled(void *opaque)
{
    Cancellation *control = opaque;
    if (!control->path) return 0;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (now.tv_sec == control->seconds && now.tv_nsec - control->nanoseconds < 100000000) return 0;
    control->seconds = now.tv_sec;
    control->nanoseconds = now.tv_nsec;
    FILE *file = fopen(control->path, "rb");
    if (!file) return 1;
    char id[32];
    int valid = fgets(id, sizeof(id), file) && strcmp(id, control->id) == 0;
    fclose(file);
    return !valid;
}

static int open_stream(AVFormatContext *input, enum AVMediaType type, Decode *stream)
{
    int index = av_find_best_stream(input, type, -1, -1, NULL, 0);
    if (index < 0) return index;
    stream->stream = input->streams[index];
    const AVCodec *codec = avcodec_find_decoder(stream->stream->codecpar->codec_id);
    if (!codec) return AVERROR_DECODER_NOT_FOUND;
    stream->codec = avcodec_alloc_context3(codec);
    if (!stream->codec || avcodec_parameters_to_context(stream->codec, stream->stream->codecpar) < 0)
        return AVERROR(EINVAL);
    stream->codec->thread_count = type == AVMEDIA_TYPE_VIDEO ? 2 : 1;
    if (codec->id == AV_CODEC_ID_H264) {
        const int64_t pixels = (int64_t) stream->codec->width * stream->codec->height;
        if (pixels >= 1280 * 720 && pixels <= 1920 * 1088) stream->codec->thread_count = 3;
    }
    stream->codec->max_pixels = 4096 * 2304;
    int opened = avcodec_open2(stream->codec, codec, NULL);
    return opened < 0 ? opened : index;
}

static int emit(char kind, double pts, const void *bytes, size_t size)
{
    return printf("%c %.6f %zu\n", kind, pts, size) >= 0
        && fwrite(bytes, 1, size, stdout) == size && fflush(stdout) == 0;
}

static int video_rotation(const AVStream *stream)
{
    const AVPacketSideData *side = av_packet_side_data_get(stream->codecpar->coded_side_data,
        stream->codecpar->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    double angle = 0;
    if (side) {
        int32_t matrix[9];
        if (side->size != sizeof(matrix)) return -1;
        memcpy(matrix, side->data, sizeof(matrix));
        if (matrix[2] || matrix[5] || matrix[8] != 1073741824
            || matrix[0] != matrix[4] || (int64_t) matrix[1] != -(int64_t) matrix[3]
            || (matrix[0] && matrix[1])) return -1;
        angle = av_display_rotation_get(matrix);
    } else {
        const AVDictionaryEntry *tag = av_dict_get(stream->metadata, "rotate", NULL, 0);
        if (tag) {
            char *end;
            angle = -strtod(tag->value, &end);
            if (*end) return -1;
        }
    }
    if (!isfinite(angle)) return -1;
    const double quarter = fmod(angle, 360.0) / 90.0;
    const int rounded = (int) lround(quarter);
    return fabs(quarter - rounded) > 0.01 ? -1 : (rounded + 4) % 4;
}

static const uint8_t *oriented_frame(Decode *stream)
{
    if (!stream->rotation) return stream->pixels;
    const int w = stream->width, h = stream->height;
    const int rotated_width = (stream->rotation % 2) ? h : w;
    const uint32_t *src = (const uint32_t *) stream->pixels;
    uint32_t *dst = (uint32_t *) stream->rotated;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            int dx, dy;
            if (stream->rotation == 1) { dx = y; dy = w - 1 - x; }
            else if (stream->rotation == 2) { dx = w - 1 - x; dy = h - 1 - y; }
            else { dx = h - 1 - y; dy = x; }
            dst[dy * rotated_width + dx] = src[y * w + x];
        }
    }
    return stream->rotated;
}

static int video_frame(Decode *stream, const AVFrame *frame, double pts)
{
    if (pts + 0.002 < stream->from || pts + 0.002 < stream->next_pts) return 1;
    pts = fmax(stream->from, pts);
    if (frame->width <= 0 || frame->height <= 0) return 0;
    if (!stream->scale || frame->width != stream->input_width || frame->height != stream->input_height
        || frame->format != stream->input_format) {
        stream->scale = sws_getCachedContext(stream->scale, frame->width, frame->height, frame->format,
            stream->width, stream->height, AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR,
            NULL, NULL, NULL);
        stream->input_width = frame->width;
        stream->input_height = frame->height;
        stream->input_format = frame->format;
    }
    if (!stream->pixels) {
        stream->pixels = av_malloc((size_t) stream->width * stream->height * 4);
        if (stream->rotation) stream->rotated = av_malloc((size_t) stream->width * stream->height * 4);
    }
    if (!stream->scale || !stream->pixels
        || (stream->rotation && !stream->rotated)) return 0;
    uint8_t *planes[] = {stream->pixels};
    int strides[] = {stream->width * 4};
    if (sws_scale(stream->scale, (const uint8_t *const *) frame->data, frame->linesize,
            0, frame->height, planes, strides) != stream->height) return 0;
    stream->next_pts = pts + 1.0 / 30.0;
    return emit('V', pts, oriented_frame(stream), (size_t) stream->height * strides[0]);
}

static int audio_frame(Decode *stream, const AVFrame *frame, double pts)
{
    if (frame->sample_rate <= 0 || frame->nb_samples > 8192
        || pts + (double) frame->nb_samples / frame->sample_rate <= stream->from) return 1;
    if (!stream->resample) {
        AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
        if (swr_alloc_set_opts2(&stream->resample, &stereo, AV_SAMPLE_FMT_S16,
                AUDIO_RATE, &frame->ch_layout, frame->format, frame->sample_rate, 0, NULL) < 0
            || swr_init(stream->resample) < 0) return 0;
    }
    int16_t samples[8192 * AUDIO_CHANNELS];
    uint8_t *output = (uint8_t *) samples;
    int count = swr_convert(stream->resample, &output, 8192,
        (const uint8_t **) frame->extended_data, frame->nb_samples);
    if (count < 0) return 0;
    int trim = pts < stream->from ? (int) ceil((stream->from - pts) * AUDIO_RATE) : 0;
    if (trim >= count) return 1;
    return emit('A', fmax(stream->from, pts), samples + trim * AUDIO_CHANNELS,
        (size_t) (count - trim) * AUDIO_CHANNELS * sizeof(int16_t));
}

static int decode(Decode *stream, AVPacket *packet, AVFrame *frame)
{
    int result = avcodec_send_packet(stream->codec, packet);
    if (result == AVERROR_INVALIDDATA && packet) return ++stream->corrupt_packets <= 5;
    if (result < 0 && result != AVERROR_EOF) return 0;
    while ((result = avcodec_receive_frame(stream->codec, frame)) >= 0) {
        stream->corrupt_packets = 0;
        double pts = frame->best_effort_timestamp == AV_NOPTS_VALUE ? AV_NOPTS_VALUE
            : frame->best_effort_timestamp * av_q2d(stream->stream->time_base) - stream->origin;
        int ok = pts == AV_NOPTS_VALUE || (stream->codec->codec_type == AVMEDIA_TYPE_VIDEO
            ? video_frame(stream, frame, pts) : audio_frame(stream, frame, pts));
        av_frame_unref(frame);
        if (!ok) return 0;
    }
    if (result == AVERROR_INVALIDDATA && packet) return ++stream->corrupt_packets <= 5;
    return result == AVERROR(EAGAIN) || result == AVERROR_EOF;
}

static int configure_video(AVFormatContext *input, Decode *video, int max_edge)
{
    if (video->stream->disposition & AV_DISPOSITION_ATTACHED_PIC) return 0;
    if (video->codec->width <= 0 || video->codec->height <= 0
        || video->codec->width > 4096 || video->codec->height > 4096
        || (int64_t) video->codec->width * video->codec->height > video->codec->max_pixels) return 0;
    AVRational aspect = av_guess_sample_aspect_ratio(input, video->stream, NULL);
    video->rotation = video_rotation(video->stream);
    if (video->rotation < 0) return 0;
    double display_width = video->codec->width;
    if (aspect.num > 0 && aspect.den > 0) display_width *= av_q2d(aspect);
    const double ratio = fmin(1, (double) max_edge / fmax(display_width, video->codec->height));
    video->width = (int) fmax(2, round(display_width * ratio));
    video->height = (int) fmax(2, round(video->codec->height * ratio));
    return 1;
}

int main(int argc, char **argv)
{
    if (argc != 3 && argc != 5 && argc != 6) return 1;
    const int audio_only = argc == 6 && !strcmp(argv[5], "audio");
    const int video_only = argc == 6 && !strcmp(argv[5], "video");
    if (argc == 6 && !audio_only && !video_only) return 1;
    char *end;
    double start = strtod(argv[2], &end);
    if (*end || !isfinite(start) || start < 0 || start > 86400) return 1;
    const struct rlimit memory = {160 * 1024 * 1024, 160 * 1024 * 1024};
    if (setrlimit(RLIMIT_AS, &memory)) return 1;
    av_log_set_level(AV_LOG_QUIET);
    Cancellation control = {argc >= 5 ? argv[3] : NULL, argc >= 5 ? argv[4] : NULL, -1, 0};
    AVFormatContext *input = avformat_alloc_context();
    if (!input || cancelled(&control)) {
        avformat_free_context(input);
        return 1;
    }
    input->interrupt_callback.callback = cancelled;
    input->interrupt_callback.opaque = &control;
    AVDictionary *options = NULL;
    AVFrame *frame = NULL;
    AVPacket *packet = NULL;
    Decode video = {.from = start}, audio = {.from = start};
    int ok = 0;
    const char *error = "could not open the container";
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    av_dict_set(&options, "format_whitelist", "mov,matroska,webm,avi,mpeg,mpegts,mpegvideo,asf,flv,dv,ogg", 0);
    av_dict_set(&options, "enable_drefs", "0", 0);
    av_dict_set(&options, "use_absolute_path", "0", 0);
    av_dict_set(&options, "probesize", "524288", 0);
    if (avformat_open_input(&input, argv[1], NULL, &options) < 0
        || avformat_find_stream_info(input, NULL) < 0) goto finish;
    error = "unsupported codec or frame layout";
    const int video_index = audio_only ? -1 : open_stream(input, AVMEDIA_TYPE_VIDEO, &video);
    const int audio_index = video_only ? -1 : open_stream(input, AVMEDIA_TYPE_AUDIO, &audio);
    const int audio_metadata = video_only ? av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0) : audio_index;
    if ((!audio_only && (video_index < 0 || !configure_video(input, &video, MAX_EDGE)))
        || (audio.stream && audio_index < 0)) goto finish;
    double origin = input->start_time == AV_NOPTS_VALUE ? 0 : (double) input->start_time / AV_TIME_BASE;
    video.origin = audio.origin = origin;
    if (start > 0 && !(audio_only && audio_index < 0)
        && av_seek_frame(input, -1, (int64_t) ((start + origin) * AV_TIME_BASE),
            AVSEEK_FLAG_BACKWARD) < 0) goto finish;
    frame = av_frame_alloc();
    packet = av_packet_alloc();
    const int sideways = video.rotation % 2;
    if (!frame || !packet || printf("S %d %d %d %.6f %s %s %s\n", sideways ? video.height : video.width,
            sideways ? video.width : video.height, audio_metadata >= 0,
            input->duration > 0 ? (double) input->duration / AV_TIME_BASE : 0,
            input->iformat->name, video.codec ? avcodec_get_name(video.codec->codec_id) : "none",
            audio_metadata >= 0 ? avcodec_get_name(input->streams[audio_metadata]->codecpar->codec_id) : "none") < 0
            || fflush(stdout))
        goto finish;
    if (audio_only && audio_index < 0) {
        puts("E");
        fflush(stdout);
        ok = 1;
        goto finish;
    }
    error = "could not read or decode the remaining packets";
    int result;
    while ((result = av_read_frame(input, packet)) >= 0) {
        if (cancelled(&control)) goto finish;
        int index = packet->stream_index;
        int decoded = index == video_index ? decode(&video, packet, frame)
            : index == audio_index ? decode(&audio, packet, frame) : 1;
        av_packet_unref(packet);
        if (!decoded) {
            error = index == video_index ? "video decoder stopped" : "audio decoder stopped";
            goto finish;
        }
    }
    ok = result == AVERROR_EOF && (video_index < 0 || decode(&video, NULL, frame))
        && (audio_index < 0 || decode(&audio, NULL, frame));
    if (ok) { puts("E"); fflush(stdout); }
finish:
    if (!ok && !cancelled(&control)) {
        printf("X %s\n", error);
        fflush(stdout);
    }
    av_dict_free(&options);
    av_packet_free(&packet);
    av_frame_free(&frame);
    avcodec_free_context(&video.codec);
    avcodec_free_context(&audio.codec);
    sws_freeContext(video.scale);
    swr_free(&audio.resample);
    av_free(video.pixels);
    av_free(video.rotated);
    avformat_close_input(&input);
    return ok ? 0 : 1;
}
