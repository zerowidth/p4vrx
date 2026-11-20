/* The Nano's stage B stream (fpga/rtl/hdz_sb.v): slots and per-symbol headers on the bus, assembled into frames
 * as models/hdz_stageb.py's assemble() does, as two bit planes (HP and LP pairs) the codec reads each block from in
 * two runs, then decoded. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "hdzrx.h"

#define MAX_SLOTS 824

/* A captured word to the Nano's 14 lanes: the P4 stores D6..D0 in bits 7..1 and D13..D7 in bits 15..9. */
static unsigned lanes14(uint16_t w)
{
    return ((w >> 1) & 0x7f) | (((w >> 9) & 0x7f) << 7);
}

static int feed_word(hz_stream *s, uint16_t raw)
{
    unsigned d = lanes14(raw), kind = d >> 12, v = d & 0xfff;
    if (kind == 1) {
        /* slot words in pairs, six slots' HP bits then their LP bits */
        if (!s->nslots) s->start = s->next;
        s->nslots += 3;
    } else if (kind == 2) {
        s->t = v;
    } else if (kind == 3) {
        /* the last pair holds n_last slots (6: full; 0: there were none) */
        int n_last = v & 7;
        if (n_last && n_last < 6 && s->nslots >= 6) s->nslots -= 6 - n_last;
        if (s->n == s->cap) {
            int cap = s->cap ? 2 * s->cap : 1024;
            hz_slot_sym *more = realloc(s->sym, (size_t)cap * sizeof *more);
            if (!more) return -1;
            s->sym = more, s->cap = cap;
        }
        hz_slot_sym *y = &s->sym[s->n++];
        y->t = s->t;
        y->train = v >> 11 & 1;
        y->data = v >> 10 & 1;
        y->frame = v >> 9 & 1;
        y->special = v >> 8 & 1;
        y->off = v >> 3 & 31;
        y->slot0 = s->start;
        y->nslots = s->nslots;
        s->nslots = 0;
    }
    return 0;
}

/* Idle, almost half the bus: no lanes high, only the two bits the P4 ties high. */
#define IDLE 0x0101u
#define IDLE2 (IDLE | IDLE << 16)

/* Parses words [s->next, to) onto the symbol history, growing it as needed; -1 if it couldn't. Two words at a time
 * where it can: idle words and slot words (kind 1, raw bits 15..14 = 01) mostly come in pairs. */
int hz_stream_feed(hz_stream *s, uint32_t to)
{
    /* locals: the build doesn't assume strict aliasing, so fields would be reloaded after every store */
    const uint16_t *ring = s->ring;
    uint32_t mask = s->mask, next = s->next, nslots = (uint32_t)s->nslots;
    for (; next != to; ++next) {
        if (!(next & 1) && to - next >= 2) break;
        uint16_t raw = ring[next & mask];
        if (raw == IDLE) continue;
        s->next = next, s->nslots = (int)nslots;
        if (feed_word(s, raw) < 0) return -1;
        nslots = (uint32_t)s->nslots;
    }
    for (; to - next >= 2; next += 2) {
        /* runs of idle eight words at a time, the loads issued together */
        while (!(next & 7) && to - next >= 8) {
            const uint32_t *q = (const uint32_t *)&ring[next & mask];
            uint32_t q0 = q[0], q1 = q[1], q2 = q[2], q3 = q[3];
            if ((q0 ^ IDLE2) | (q1 ^ IDLE2) | (q2 ^ IDLE2) | (q3 ^ IDLE2)) break;
            next += 8;
        }
        if (to - next < 2) break;
        uint32_t w = *(const uint32_t *)&ring[next & mask];
        if (w == IDLE2) continue;
        if ((w & 0xc000c000u) == 0x40004000u) {
            if (!nslots) s->start = next;
            nslots += 6;
            continue;
        }
        s->nslots = (int)nslots;
        s->next = next;
        if ((w & 0xffff) != IDLE && feed_word(s, (uint16_t)w) < 0) return -1;
        s->next = next + 1;
        if (w >> 16 != IDLE && feed_word(s, (uint16_t)(w >> 16)) < 0) return -1;
        nslots = (uint32_t)s->nslots;
    }
    for (; next != to; ++next) {
        uint16_t raw = ring[next & mask];
        if (raw == IDLE) continue;
        s->next = next, s->nslots = (int)nslots;
        if (feed_word(s, raw) < 0) return -1;
        nslots = (uint32_t)s->nslots;
    }
    s->next = next, s->nslots = (int)nslots;
    return 0;
}

void hz_stream_init(hz_stream *s, const uint16_t *ring, uint32_t mask, uint32_t from)
{
    memset(s, 0, sizeof *s);
    s->ring = ring, s->mask = mask, s->next = from;
}

void hz_stream_free(hz_stream *s)
{
    free(s->sym);
    s->sym = NULL, s->n = s->cap = 0;
}

/* Bits appended MSB first to a plane of 32-bit words. */
typedef struct {
    uint32_t *w;
    uint32_t acc;
    int have;
    size_t k;
} plane_t;

static inline void plane_put(plane_t *p, uint32_t v, int n)
{
    /* v's n bits are its top ones */
    p->acc |= v >> p->have;
    if (p->have + n >= 32) {
        p->w[p->k++] = p->acc;
        p->acc = p->have ? v << (32 - p->have) : 0;
        p->have += n - 32;
    } else {
        p->have += n;
    }
}

static inline void plane_end(plane_t *p)
{
    p->w[p->k] = p->acc, p->w[p->k + 1] = p->w[p->k + 2] = 0;
}

/* A symbol's slots onto the planes from its slot word pairs (only slot and idle words come between its first and
 * last). */
static void unpack(const hz_stream *st, const hz_slot_sym *s, plane_t *hp, plane_t *lp)
{
    int left = s->nslots, second = 0;
    unsigned first = 0;
    for (uint32_t i = (uint32_t)s->slot0; left > 0; ++i) {
        unsigned d = lanes14(st->ring[i & st->mask]);
        if (d >> 12 != 1) continue;
        if (!second) {
            first = d & 0xfff, second = 1;
            continue;
        }
        int k = left < 6 ? left : 6;
        plane_put(hp, first << 20, 2 * k), plane_put(lp, (d & 0xfff) << 20, 2 * k);
        left -= k, second = 0;
    }
}

static inline int ones32(uint32_t x)
{
    x -= x >> 1 & 0x55555555;
    x = (x & 0x33333333) + (x >> 2 & 0x33333333);
    x = (x + (x >> 4)) & 0x0f0f0f0f;
    return (int)((x * 0x01010101) >> 24);
}

static int64_t now(const hz_opts *o) { return o->now_us ? o->now_us() : 0; }

/* Whether another run starts after this one with its frame complete too (a cheap test: the next run and the one after) */
static int later_frame(const hz_slot_sym *sym, int ns, int run)
{
    int runs = 0;
    for (int k = run + 2; k < ns && runs < 2; ++k) runs += sym[k].train && !sym[k - 1].train;
    return runs >= 2;
}

/* Frames from the history whose first data symbol starts after s->done, each assembled from the ring as planes and
 * decoded (unless o->no_picture) and handed to cb; frames with words older than `oldest` (overwritten) are skipped.
 * Symbols no later frame can use are dropped. Returns the frames handed out, or -1 on no memory. */
int hz_stream_frames(hz_stream *s, uint32_t oldest, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx)
{
    hz_slot_sym *sym = s->sym;
    const int ns = s->n;
    int frames = 0, keep = 0;
    /* A run starts the symbol before its first coherent one; the stream marks only the coherent ones. */
    int prev = -1;
    for (int k = 1; k < ns; ++k) {
        if (!(sym[k].train && !sym[k - 1].train)) continue;
        int run = k - 1;
        if (info && info->nruns < HZ_MAX_RUNS) info->runs[info->nruns][0] = info->runs[info->nruns][1] = run + s->base, ++info->nruns;
        if (prev < 0) {
            prev = run;
            continue;
        }
        int a = prev, b = a + 1;
        prev = run;
        keep = a;
        while (b < ns && sym[b].train) ++b;
        if (s->max_frames && s->frames >= s->max_frames) continue;
        const hz_mode *m = o->mode ? hz_mode_by_name(o->mode) : hz_mode_detect(b - a, run - a);
        int nd = m->ndata, xi = run - 2;
        if (b + nd > ns || xi < b) continue;
        if (s->any_done && (int32_t)((uint32_t)sym[b].slot0 - s->done) <= 0) continue;
        if ((int32_t)((uint32_t)sym[a].slot0 - oldest) < 0) continue;
        /* symbols lost on the way would put the wrong ones in */
        int ok = 1;
        for (int u = b; u <= xi && ok; ++u) ok = ((sym[u].t - sym[b].t) & 0xfff) == (unsigned)(u - b);
        for (int u = b; u < b + nd && ok; ++u) ok = sym[u].data && sym[u].nslots > 0;
        if (!ok || !sym[xi].data) continue;
        s->done = (uint32_t)sym[b].slot0, s->any_done = 1;
        /* live: only the newest complete frame is worth the time; a later one in this history supersedes it */
        if (s->latest && later_frame(sym, ns, run)) {
            ++s->skipped;
            continue;
        }
        int64_t t0 = now(o);
        hz_frame f = {.index = s->frames, .mode = m, .width = 16 * m->cols, .height = 8 * m->rows, .o0 = -1};
        size_t total = 0, words = (size_t)(nd + 1) * MAX_SLOTS * 2 / 32 + 4;
        uint32_t *hpw = malloc(words * 4), *lpw = malloc(words * 4);
        int16_t *Y = NULL, *Cb = NULL, *Cr = NULL;
        if (!o->row_out && !o->no_picture) {
            Y = malloc((size_t)f.width * f.height * 2), Cb = malloc((size_t)f.width / 2 * f.height * 2);
            Cr = malloc((size_t)f.width / 2 * f.height * 2);
        }
        uint8_t *missing = malloc((size_t)m->rows * m->cols);
        if (!hpw || !lpw || (!o->row_out && !o->no_picture && (!Y || !Cb || !Cr)) || !missing) {
            free(hpw), free(lpw), free(Y), free(Cb), free(Cr), free(missing);
            return -1;
        }
        plane_t hpp = {hpw, 0, 0, 0}, lpp = {lpw, 0, 0, 0};
        for (int u = b; u < b + nd; ++u) {
            if (sym[u].special) {
                if (f.nspecials < 32) f.specials[f.nspecials++] = u - b;
                continue;
            }
            unpack(s, &sym[u], &hpp, &lpp), total += (size_t)sym[u].nslots;
        }
        unpack(s, &sym[xi], &hpp, &lpp), total += (size_t)sym[xi].nslots;
        plane_end(&hpp), plane_end(&lpp);
        /* 0/180 degrees: descrambled HP bits of a picture are mostly zero (the words past the end are zero) */
        long ones = 0;
        for (size_t q = 0; q < (2 * total + 31) / 32; ++q) ones += ones32(hpw[q]);
        long zeros = 2 * (long)total - ones;
        f.hp_zero_fraction = (float)zeros / (2.0f * (float)total);
        if (f.hp_zero_fraction < 0.5f) {
            for (size_t q = 0; q < (2 * total + 31) / 32; ++q) hpw[q] = ~hpw[q];
            f.rot = 2;
        }
        f.hp = hpw, f.lp = lpw, f.nslots = (int)total;
        int64_t t1 = now(o);
        if (info) info->us[HZ_T_STREAM] += t1 - t0;
        const hz_slots_t src = hz_frame_slots(&f);
        if (!o->no_picture) f.nmissing = hz_decode_picture(m, &src, !o->no_conceal, Y, Cb, Cr, missing, o);
        if (info) info->us[HZ_T_CODEC] += now(o) - t1;
        f.y = Y, f.cb = Cb, f.cr = Cr, f.missing = missing;
        char name[32];
        snprintf(name, sizeof name, "f%d.hp", s->frames);
        if (o->dump && (!o->want || o->want(o->ctx, name))) o->dump(o->ctx, name, hpw, (2 * total + 31) / 32 * 4);
        if (cb) cb(ctx, &f);
        free(hpw), free(lpw), free(Y), free(Cb), free(Cr), free(missing);
        ++s->frames, ++frames;
    }
    /* keep from the last run that could still start a frame */
    if (prev >= 0) keep = prev;
    if (keep > 0) {
        memmove(sym, sym + keep, (size_t)(ns - keep) * sizeof *sym);
        s->n = ns - keep, s->base += keep;
    }
    return frames;
}

int hz_receive_slots(const uint16_t *w, size_t n, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx)
{
    memset(info, 0, sizeof *info);
    int64_t t0 = now(o);
    hz_stream s;
    hz_stream_init(&s, w, ~0u, 0);
    s.max_frames = o->max_frames > 0 ? o->max_frames : 99;
    int err = hz_stream_feed(&s, (uint32_t)n);
    info->nsym = s.n;
    info->us[HZ_T_STREAM] += now(o) - t0;
    int frames = err < 0 ? -1 : hz_stream_frames(&s, 0, o, info, cb, ctx);
    info->frames = frames;
    hz_stream_free(&s);
    return frames;
}
