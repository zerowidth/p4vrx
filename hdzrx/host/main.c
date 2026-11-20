/* Mac build of the receiver: decode a capture and write each stage's intermediates for tools/hdzcompare.py.
 *
 *     hdzrx_host PREFIX OUTDIR [--window N] [--frames N] [--dump all|none|name,name] [--no-conceal]
 *         [--mode NAME] [--ref-runs] [--no-gap] [--force] [--causal 1|2] [--stream 1|2]
 *         [--words FILE: the Nano's symbol stream, as models/hdz_front.py writes it, instead of the capture]
 *         [--slots FILE: the Nano's stage B stream (fpga/rtl/hdz_sb.v) as the P4 captures it, instead of the capture]
 *         [--strips: with --slots, the codec's rows of records as the P4 takes them, put back into planes]
 *         [--ring N: with --slots, the words through a 2^N-word ring in 63 KB pieces, as the P4's DMA fills one]
 *         [--jpeg Q: each frame also as a baseline JPEG, AC terms quantised by Q, and at its coded width]
 *
 * Takes the first N samples (default 1,400,000, what the P4 decodes) after the capture's unsettled ones. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../hdzrx.h"

static const char *s_out, *s_dump = "all", *s_words;

static int want(void *ctx, const char *name)
{
    (void)ctx;
    if (!strcmp(s_dump, "all")) return 1;
    if (!strcmp(s_dump, "none")) return 0;
    const char *p = strstr(s_dump, name);
    size_t n = strlen(name);
    return p && (p == s_dump || p[-1] == ',') && (p[n] == 0 || p[n] == ',');
}

static void dump(void *ctx, const char *name, const void *d, size_t n)
{
    (void)ctx;
    char path[1024];
    snprintf(path, sizeof path, "%s/%s.bin", s_out, name);
    FILE *f = fopen(path, "wb");
    fwrite(d, 1, n, f);
    fclose(f);
}

static int64_t now_us(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

static FILE *s_frames;
/* --ring N: with --slots, the words through a 2^N-word ring in 63 KB pieces, as the P4's DMA fills its ring */
static int s_ring_bits;
/* --jpeg Q: each frame also as fN.jpg (AC terms quantised by Q) and at its coded width as fN.coded.ppm */
static int s_jpeg;
/* --strips: the codec's rows of records put back into planes here, to check them against its own planes */
static int16_t s_y[1920 * 1080], s_cb[960 * 1080], s_cr[960 * 1080];

static void row_out(void *ctx, const hz_mode *m, int row, const int16_t *y, const int16_t *cb, const int16_t *cr)
{
    (void)ctx;
    const int W = 16 * m->cols, CW = 8 * m->cols;
    memcpy(s_y + 8 * row * W, y, (size_t)8 * W * 2);
    memcpy(s_cb + 8 * row * CW, cb, (size_t)8 * CW * 2);
    memcpy(s_cr + 8 * row * CW, cr, (size_t)8 * CW * 2);
}

static void on_frame(void *ctx, const hz_frame *f)
{
    (void)ctx;
    char path[1024];
    snprintf(path, sizeof path, "%s/f%d.ppm", s_out, f->index);
    FILE *o = fopen(path, "wb");
    int dw = f->mode->wide ? f->width * 4 / 3 : f->width;
    const int16_t *Y = f->y ? f->y : s_y, *Cb = f->y ? f->cb : s_cb, *Cr = f->y ? f->cr : s_cr;
    fprintf(o, "P6 %d %d 255\n", dw, f->height);
    static uint8_t row[1920 * 3];
    for (int y = 0; y < f->height; ++y) {
        hz_row_rgb(Y + y * f->width, Cb + y * f->width / 2, Cr + y * f->width / 2, f->width, row, dw);
        fwrite(row, 1, (size_t)dw * 3, o);
    }
    fclose(o);
    if (s_jpeg && (f->slots || f->hp)) {
        uint8_t q[64];
        q[0] = 1;
        for (int k = 1; k < 64; ++k) q[k] = (uint8_t)s_jpeg;
        static uint8_t jpg[4 << 20];
        const hz_slots_t src = hz_frame_slots(f);
        size_t n = hz_jpeg_frame(f->mode, &src, 1, q, q, jpg, sizeof jpg, NULL);
        snprintf(path, sizeof path, "%s/f%d.jpg", s_out, f->index);
        FILE *j = fopen(path, "wb");
        fwrite(jpg, 1, n < sizeof jpg ? n : sizeof jpg, j);
        fclose(j);
        snprintf(path, sizeof path, "%s/f%d.coded.ppm", s_out, f->index);
        o = fopen(path, "wb");
        fprintf(o, "P6 %d %d 255\n", f->width, f->height);
        for (int y = 0; y < f->height; ++y) {
            hz_row_rgb(Y + y * f->width, Cb + y * f->width / 2, Cr + y * f->width / 2, f->width, row, f->width);
            fwrite(row, 1, (size_t)f->width * 3, o);
        }
        fclose(o);
    }
    fprintf(s_frames, "%s{\"index\": %d, \"o0\": %d, \"rot\": %d, \"hp_zero_fraction\": %.4f, \"nslots\": %d, \"concealed\": %d, \"mode\": \"%s\", \"gap\": %d, \"specials\": [",
            f->index ? ", " : "", f->index, f->o0, f->rot, f->hp_zero_fraction, f->nslots, f->nmissing, f->mode->name, f->gap);
    for (int i = 0; i < f->nspecials; ++i) fprintf(s_frames, "%s%d", i ? ", " : "", f->specials[i]);
    fprintf(s_frames, "]}");
    const hz_mode *m = f->mode;
    printf("  frame %d: %s, specials %d, %d slots (need %d, gap %d), %d records concealed, HP zero fraction %.3f\n", f->index,
           m->name, f->nspecials, f->nslots, (2 * m->luma + 2 * m->chroma) * m->cols * m->rows, f->gap, f->nmissing,
           f->hp_zero_fraction);
}

static double json_num(const char *js, const char *key, double dflt)
{
    char k[64];
    snprintf(k, sizeof k, "\"%s\"", key);
    const char *p = strstr(js, k);
    if (!p) return dflt;
    p = strchr(p + strlen(k), ':');
    return p ? atof(p + 1) : dflt;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: hdzrx_host PREFIX OUTDIR [--window N] [--frames N] [--dump LIST] [--no-conceal]\n");
        return 2;
    }
    s_out = argv[2];
    size_t window = 1400000;
    hz_opts o = {.dump = dump, .want = want, .now_us = now_us};
    int slots = 0;
    for (int i = 3; i < argc; ++i) {
        if (!strcmp(argv[i], "--window") && i + 1 < argc) window = strtoul(argv[++i], 0, 10);
        else if (!strcmp(argv[i], "--frames") && i + 1 < argc) o.max_frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--dump") && i + 1 < argc) s_dump = argv[++i];
        else if (!strcmp(argv[i], "--no-conceal")) o.no_conceal = 1;
        else if (!strcmp(argv[i], "--mode") && i + 1 < argc) o.mode = argv[++i];
        else if (!strcmp(argv[i], "--ref-runs")) o.ref_runs = 1;
        else if (!strcmp(argv[i], "--no-gap")) o.no_gap = 1;
        else if (!strcmp(argv[i], "--force")) o.force = 1;
        else if (!strcmp(argv[i], "--causal") && i + 1 < argc) o.causal = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--stream") && i + 1 < argc) o.stream = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--words") && i + 1 < argc) s_words = argv[++i];
        else if (!strcmp(argv[i], "--slots") && i + 1 < argc) s_words = argv[++i], slots = 1;
        else if (!strcmp(argv[i], "--strips")) o.row_out = row_out;
        else if (!strcmp(argv[i], "--ring") && i + 1 < argc) s_ring_bits = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--jpeg") && i + 1 < argc) s_jpeg = atoi(argv[++i]);
    }
    char path[1024];
    snprintf(path, sizeof path, "%s.json", argv[1]);
    FILE *f = fopen(path, "rb");
    if (!f) return perror(path), 1;
    static char js[65536];
    js[fread(js, 1, sizeof js - 1, f)] = 0;
    fclose(f);
    double fs = json_num(js, "sample_rate_hz", 40e6);
    size_t unsettled = (size_t)json_num(js, "unsettled_leading_samples", 0);
    snprintf(path, sizeof path, "%s.bin", argv[1]);
    f = fopen(path, "rb");
    if (!f) return perror(path), 1;
    fseek(f, 0, SEEK_END);
    size_t total = ftell(f) / 2;
    if (total <= 1400000) unsettled = 0; /* as hdzrx's load_capture */
    size_t n = total - unsettled < window ? total - unsettled : window;
    uint16_t *raw = malloc(n * 2);
    fseek(f, (long)unsettled * 2, SEEK_SET);
    n = fread(raw, 2, n, f);
    fclose(f);

    snprintf(path, sizeof path, "%s/frames.json", s_out);
    s_frames = fopen(path, "w");
    fprintf(s_frames, "[");
    hz_info info;
    int64_t t0 = now_us();
    int frames;
    if (s_words) {
        FILE *wf = fopen(s_words, "rb");
        if (!wf) return perror(s_words), 1;
        fseek(wf, 0, SEEK_END);
        size_t nw = ftell(wf) / 2;
        fseek(wf, 0, SEEK_SET);
        uint16_t *words = malloc(nw * 2);
        nw = fread(words, 2, nw, wf);
        fclose(wf);
        if (slots && s_ring_bits) {
            const uint32_t size = 1u << s_ring_bits, piece = 32256;
            uint16_t *ring = calloc(size, 2);
            hz_stream st;
            hz_stream_init(&st, ring, size - 1, 0);
            memset(&info, 0, sizeof info);
            frames = 0;
            for (uint32_t at = 0; at < nw && frames >= 0;) {
                uint32_t k = nw - at < piece ? (uint32_t)(nw - at) : piece;
                for (uint32_t i = 0; i < k; ++i) ring[(at + i) & (size - 1)] = words[at + i];
                at += k;
                if (hz_stream_feed(&st, at) < 0) frames = -1;
                int got = frames < 0 ? -1 : hz_stream_frames(&st, at > size ? at - size : 0, &o, &info, on_frame, NULL);
                frames = got < 0 ? -1 : frames + got;
            }
            hz_stream_free(&st);
        } else {
            frames = slots ? hz_receive_slots(words, nw, &o, &info, on_frame, NULL)
                           : hz_receive_symbols(words, nw, &o, &info, on_frame, NULL);
        }
    } else {
        frames = hz_receive(raw, n, fs, &o, &info, on_frame, NULL);
    }
    int64_t total_us = now_us() - t0;
    fprintf(s_frames, "]\n");
    fclose(s_frames);
    printf("%s: CP peak/mean %.2f, CFO %.0f Hz (%+d whole bins), start %d, %d symbols, %d runs, %d frames, %.0f ms\n",
           argv[1], info.cp_ratio, info.cfo_hz, info.whole_bins, info.start, info.nsym, info.nruns, frames, total_us / 1e3);
    snprintf(path, sizeof path, "%s/info.json", s_out);
    f = fopen(path, "w");
    fprintf(f, "{\"samples\": %zu, \"unsettled\": %zu, \"start\": %d, \"cfo_hz\": %.3f, \"cp_ratio\": %.4f, \"whole_bins\": %d, \"nsym\": %d, \"frames\": %d, \"runs\": [",
            n, unsettled, info.start, info.cfo_hz, info.cp_ratio, info.whole_bins, info.nsym, frames);
    for (int i = 0; i < info.nruns; ++i) fprintf(f, "%s[%d, %d]", i ? ", " : "", info.runs[i][0], info.runs[i][1]);
    fprintf(f, "], \"ms\": {");
    for (int i = 0; i < HZ_T_N; ++i) fprintf(f, "%s\"%s\": %.1f", i ? ", " : "", hz_stage_names[i], info.us[i] / 1e3);
    fprintf(f, ", \"total\": %.1f}}\n", total_us / 1e3);
    fclose(f);
    return frames < 0;
}
