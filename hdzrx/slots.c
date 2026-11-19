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

int hz_slot_symbols(const uint16_t *w, size_t n, hz_slot_sym **symp, int *max)
{
    hz_slot_sym *sym = *symp;
    int ns = 0, nslots = 0;
    size_t start = 0;
    unsigned t = 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned d = lanes14(w[i]), kind = d >> 12, v = d & 0xfff;
        if (kind == 1) {
            /* slot words in pairs, six slots' HP bits then their LP bits */
            if (!nslots) start = i;
            nslots += 3;
        } else if (kind == 2) {
            t = v;
        } else if (kind == 3) {
            /* the last pair holds n_last slots (6: full; 0: there were none) */
            int n_last = v & 7;
            if (n_last && n_last < 6 && nslots >= 6) nslots -= 6 - n_last;
            if (ns == *max) {
                hz_slot_sym *more = realloc(sym, (size_t)*max * 2 * sizeof *sym);
                if (!more) return *symp = sym, -1;
                sym = more, *max *= 2;
            }
            hz_slot_sym *s = &sym[ns++];
            s->t = t;
            s->train = v >> 11 & 1;
            s->data = v >> 10 & 1;
            s->frame = v >> 9 & 1;
            s->special = v >> 8 & 1;
            s->off = v >> 3 & 31;
            s->slot0 = start;
            s->nslots = nslots;
            nslots = 0;
        }
    }
    *symp = sym;
    return ns;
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
static void unpack(const uint16_t *w, const hz_slot_sym *s, plane_t *hp, plane_t *lp)
{
    int left = s->nslots, second = 0;
    unsigned first = 0;
    for (size_t i = s->slot0; left > 0; ++i) {
        unsigned d = lanes14(w[i]);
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

int hz_receive_slots(const uint16_t *w, size_t n, const hz_opts *o, hz_info *info, hz_frame_cb cb, void *ctx)
{
    memset(info, 0, sizeof *info);
    int64_t t0 = now(o);
    /* a data symbol is about 280 words; the table grows if training symbols (2 words) crowd it */
    int max = (int)(n / 256) + 64;
    hz_slot_sym *sym = malloc((size_t)max * sizeof *sym);
    int ns = sym ? hz_slot_symbols(w, n, &sym, &max) : -1;
    int *runs = ns >= 0 ? malloc(((size_t)ns + 1) * sizeof *runs) : NULL;
    if (!runs) {
        free(sym);
        return -1;
    }
    info->us[HZ_T_STREAM] += now(o) - t0;
    info->nsym = ns;
    /* A run starts the symbol before its first coherent one; the stream marks only the coherent ones. */
    int nrun = 0;
    for (int k = 1; k < ns; ++k)
        if (sym[k].train && !sym[k - 1].train) runs[nrun++] = k - 1;
    info->nruns = nrun < HZ_MAX_RUNS ? nrun : HZ_MAX_RUNS;
    for (int i = 0; i < info->nruns; ++i) info->runs[i][0] = info->runs[i][1] = runs[i];
    int frames = 0;
    for (int i = 0; i + 1 < nrun && frames < (o->max_frames > 0 ? o->max_frames : 99); ++i) {
        int a = runs[i], b = a + 1;
        while (b < ns && sym[b].train) ++b;
        const hz_mode *m = o->mode ? hz_mode_by_name(o->mode) : hz_mode_detect(b - a, runs[i + 1] - a);
        int nd = m->ndata, xi = runs[i + 1] - 2;
        if (b + nd > ns || xi < b) continue;
        /* symbols lost on the way would put the wrong ones in */
        int ok = 1;
        for (int u = b; u <= xi && ok; ++u) ok = ((sym[u].t - sym[b].t) & 0xfff) == (unsigned)(u - b);
        for (int u = b; u < b + nd && ok; ++u) ok = sym[u].data && sym[u].nslots > 0;
        if (!ok || !sym[xi].data) continue;
        t0 = now(o);
        hz_frame f = {.index = frames, .mode = m, .width = 16 * m->cols, .height = 8 * m->rows, .o0 = -1};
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
            frames = -1;
            break;
        }
        plane_t hpp = {hpw, 0, 0, 0}, lpp = {lpw, 0, 0, 0};
        for (int u = b; u < b + nd; ++u) {
            if (sym[u].special) {
                if (f.nspecials < 32) f.specials[f.nspecials++] = u - b;
                continue;
            }
            unpack(w, &sym[u], &hpp, &lpp), total += (size_t)sym[u].nslots;
        }
        unpack(w, &sym[xi], &hpp, &lpp), total += (size_t)sym[xi].nslots;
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
        info->us[HZ_T_STREAM] += t1 - t0;
        const hz_slots_t src = hz_frame_slots(&f);
        if (!o->no_picture) f.nmissing = hz_decode_picture(m, &src, !o->no_conceal, Y, Cb, Cr, missing, o);
        info->us[HZ_T_CODEC] += now(o) - t1;
        f.y = Y, f.cb = Cb, f.cr = Cr, f.missing = missing;
        char name[32];
        snprintf(name, sizeof name, "f%d.hp", frames);
        if (o->dump && (!o->want || o->want(o->ctx, name))) o->dump(o->ctx, name, hpw, (2 * total + 31) / 32 * 4);
        if (cb) cb(ctx, &f);
        free(hpw), free(lpw), free(Y), free(Cb), free(Cr), free(missing);
        ++frames;
    }
    info->frames = frames;
    free(sym), free(runs);
    return frames;
}
