/* HDZero 720p60 burst receiver: a C port of hdzero-captures' hdzrx (phy.py, codec.py). Plain C, so the same code
 * runs on the P4 and on the Mac, where tools/hdzcompare.py checks each stage against hdzrx. */
#pragma once

#include <complex.h>
#include <stddef.h>
#include <stdint.h>

#define HZ_FS 27e6
#define HZ_N 1024
#define HZ_CP 32
#define HZ_SYM (HZ_N + HZ_CP)
#define HZ_MAX_RUNS 16
#define HZ_MAX_DATA 817
/* CP peak over mean: HDZero reads 3-7 (2.9 over 200 ms, which timing drift smears), analog FM and noise 1.0-1.4, whose flat stretches still look like training runs. */
#define HZ_MIN_CP 1.8f

/* A video mode (hdzero-reference's modes.py, SPEC 3.6): the PHY is the same in all; these sizes differ. */
typedef struct {
    const char *name;
    float frame_symbols; /* training run to training run, average */
    int ndata;           /* data symbols in a frame, specials included */
    int specials;        /* special symbols in a regular frame */
    int luma, chroma;    /* slots of a luma and a chroma block; a record has two of each */
    int cols, rows;      /* records across (16 pixels each) and down (8 pixels each) */
    int wide;            /* 1: 16:9 picture (720p60, 540p90, 1080p30); 0: 4:3 (960x720p60) */
} hz_mode;

extern const hz_mode hz_modes[];
extern const int hz_nmodes;
const hz_mode *hz_mode_by_name(const char *name);
/* SPEC 3.6's detection: from the frame's length to the next training run if known (frame_symbols < 0 if not),
 * else from its training run's length. */
const hz_mode *hz_mode_detect(int ntrain, int frame_symbols);

typedef float complex hz_cf;

typedef struct {
    /* Each stage's intermediate goes here by name (host: a file; P4: base64 on the console), if set. */
    void (*dump)(void *ctx, const char *name, const void *data, size_t bytes);
    void *ctx;
    /* Which dumps are wanted: called before building one, so unwanted large ones cost nothing. */
    int (*want)(void *ctx, const char *name);
    void *(*alloc)(size_t bytes);
    /* For the decoder's 150 KB of tables and scratch, read on every bin: fast memory if there is some free. */
    void *(*alloc_fast)(size_t bytes);
    void (*release)(void *p);
    int64_t (*now_us)(void);
    /* Called every few milliseconds of work, so a long decode can let other tasks run. */
    void (*yield)(void);
    /* Optional buffer for the 27 MS/s samples (8 bytes a sample), the biggest allocation. */
    hz_cf *y_buf;
    size_t y_cap;
    int max_frames;
    /* 1: decode records on noisy bins instead of concealing them. */
    int no_conceal;
    /* NULL: detect each frame's mode; else one of hz_modes by name. */
    const char *mode;
    /* 1: hdzero-reference's training-run rule (over 0.7, gaps of 2 bridged, end trimmed to 0.85 then extended
     * while over 0.5, at least 8) instead of hdzrx's (over 0.6, 10 in a row). */
    int ref_runs;
    /* 1: leave out the gap rule (SPEC 7.2), as hdzrx does. */
    int no_gap;
    /* 1: decode frames even when the CP correlation says this isn't OFDM (under HZ_MIN_CP). */
    int force;
    /* 1: each frame takes its pilot offset, trim and noisy bins from the frame before (the first frame its own), as a
     * streaming receiver would; for stage B in the Nano. */
    int causal;
    /* 1: hz_receive_symbols runs stage B as the Nano would, symbol by symbol (docs/hdzero-fpga.md). */
    int stream;
    /* Runs fn(a) and fn(b) at once, on two cores, and returns when both have; NULL: one after the other. */
    void (*both)(void (*fn)(void *), void *a, void *b);
    /* If set, the codec hands out each row of records (8 lines, 4 with half) as it's done, from either core, instead
     * of filling the frame's planes, which are then NULL: y W wide, cb and cr W / 2, its lines one after another. */
    void (*row_out)(void *ctx, const hz_mode *m, int row, const int16_t *y, const int16_t *cb, const int16_t *cr);
    /* 1: with row_out, the half-size picture, each block's 4x4 low terms through a 4-point IDCT (480x360 at 720p). */
    int half;
    /* 1: hz_receive_slots hands out each frame's slots without decoding a picture (for the JPEG writer). */
    int no_picture;
} hz_opts;

enum { HZ_T_LOAD, HZ_T_RESAMPLE, HZ_T_SYNC, HZ_T_WHOLE_BIN, HZ_T_RUNS, HZ_T_EQUALIZE, HZ_T_STREAM, HZ_T_CODEC, HZ_T_N };
extern const char *const hz_stage_names[HZ_T_N];

typedef struct {
    int start;
    double cfo_hz;
    float cp_ratio;
    int whole_bins;
    int nsym;
    int nruns;
    int runs[HZ_MAX_RUNS][2];
    int frames;
    int64_t us[HZ_T_N];
} hz_info;

typedef struct {
    int index;
    const hz_mode *mode;
    int width, height; /* coded picture: 16 cols by 8 rows */
    int gap;           /* slots not sent (the gap rule) */
    int o0;
    int rot;
    float hp_zero_fraction;
    int nspecials;
    int specials[32];
    /* One slot per byte: bits b0..b3 in bits 0..3, bit 4 set if the slot is on a noisy bin, bit 5 if it wasn't sent.
     * NULL when the slots come as bit planes instead (the Nano's stream): hp the slots' b0 b1 pairs, lp their b2 b3,
     * two bits a slot, MSB first, in 32-bit words with two to spare past the end. */
    const uint8_t *slots;
    const uint32_t *hp, *lp;
    int nslots;
    /* height x width luma and height x width/2 chroma, as hdzrx's planes rounded (luma around 128, chroma around 0). */
    const int16_t *y, *cb, *cr;
    const uint8_t *missing;
    int nmissing;
} hz_frame;

typedef void (*hz_frame_cb)(void *ctx, const hz_frame *f);

/* A frame's slots for the codec and the JPEG writer, in either form */
typedef struct {
    const uint8_t *slots;
    const uint32_t *hp, *lp;
    int nslots;
} hz_slots_t;

static inline hz_slots_t hz_frame_slots(const hz_frame *f)
{
    hz_slots_t s = {f->slots, f->hp, f->lp, f->nslots};
    return s;
}

/* raw: the capture's u16 words (I low byte, Q high byte, int8 each). Returns frames decoded, or -1 on no memory. */
int hz_receive(const uint16_t *raw, size_t n, double fs_in, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx);

/* The same receiver on the Nano's per-symbol spectra (16-bit bus words, models/hdz_front.py's format, with idle
 * words anywhere; the buffer is compacted in place) instead of samples: whole bins, training runs, frames and codec as above. info->start is the first symbol used. */
int hz_receive_symbols(uint16_t *words, size_t n, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx);
/* Removes the idle words in place (hz_receive_symbols does it first); returns the words left. */
size_t hz_drop_idle(uint16_t *words, size_t n);
int hz_symbol_run(const uint16_t *words, size_t n, int *off, int max, int *first_count);

/* The Nano's stage B stream (fpga/rtl/hdz_sb.v): one symbol's header, and where its slots went. */
typedef struct {
    unsigned t;          /* symbol count, 12 bits */
    int train, data, frame, special, off;
    size_t slot0;        /* the word its first slot is in */
    int nslots;
} hz_slot_sym;
/* The stream as it arrives: words at absolute indices, ring[i & mask] (a linear buffer: mask ~0), parsed into a
 * history of symbols (slot0 the absolute index of its first slot word) from which complete frames are taken. */
typedef struct {
    const uint16_t *ring;
    uint32_t mask, next, start, done;
    unsigned t;
    int nslots, any_done;
    hz_slot_sym *sym;
    int n, cap, base, frames, max_frames;
    int latest, skipped;   /* latest: hand out only the newest complete frame, counting the ones passed over */
} hz_stream;
void hz_stream_init(hz_stream *s, const uint16_t *ring, uint32_t mask, uint32_t from);
int hz_stream_feed(hz_stream *s, uint32_t to);
int hz_stream_frames(hz_stream *s, uint32_t oldest, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx);
void hz_stream_free(hz_stream *s);
/* Frames from the stream, as models/hdz_stageb.py's assemble(), decoded. Returns frames decoded, or -1 on no memory. */
int hz_receive_slots(const uint16_t *words, size_t n, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx);

/* Section 11.2's display stage for one row: `coded` pixels to `width` RGB pixels. */
void hz_row_rgb(const int16_t *y, const int16_t *cb, const int16_t *cr, int coded, uint8_t *rgb, int width);

/* Internal, shared between phy.c and codec.c. */
void hz_fft(hz_cf *x);
void hz_bench_row(const hz_mode *m, const hz_slots_t *row, int s, int reps, int16_t *strip);
/* A frame's slots as a baseline JPEG (4:2:2, W x H coded, range expanded, a restart marker a row), concealed as the
 * codec does, its halves on both cores if o->both; qy and qc in zigzag order. Returns its bytes, or more than cap if it
 * didn't fit. */
size_t hz_jpeg_frame(const hz_mode *m, const hz_slots_t *src, int conceal, const uint8_t qy[64], const uint8_t qc[64],
                     uint8_t *out, size_t cap, const hz_opts *o);
int hz_decode_picture(const hz_mode *m, const hz_slots_t *src, int conceal, int16_t *Y, int16_t *Cb, int16_t *Cr,
                      uint8_t *missing, const hz_opts *o);
