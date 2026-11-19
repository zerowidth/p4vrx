/* The Nano's stage B stream (fpga/rtl/hdz_sb.v): slots and per-symbol headers on the bus, assembled into frames
 * as models/hdz_stageb.py's assemble() does, then decoded. */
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
            if (!nslots) start = i;
            nslots += 3;
        } else if (kind == 2) {
            t = v;
        } else if (kind == 3) {
            /* the last slot word holds n_last slots (3: full; 0: there were none) */
            int n_last = v >> 1 & 3;
            if (n_last && n_last < 3 && nslots >= 3) nslots -= 3 - n_last;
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

/* A symbol's slots, one a byte, from its slot words (only slot and idle words come between its first and last). */
static uint8_t *unpack(const uint16_t *w, const hz_slot_sym *s, uint8_t *out)
{
    int left = s->nslots;
    for (size_t i = s->slot0; left > 0; ++i) {
        unsigned d = lanes14(w[i]);
        if (d >> 12 != 1) continue;
        unsigned v = d & 0xfff;
        out[0] = v & 15;
        if (left > 1) out[1] = v >> 4 & 15;
        if (left > 2) out[2] = v >> 8;
        int k = left < 3 ? left : 3;
        out += k, left -= k;
    }
    return out;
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
        size_t total = 0;
        uint8_t *slots = malloc((size_t)(nd + 1) * MAX_SLOTS);
        int16_t *Y = NULL, *Cb = NULL, *Cr = NULL;
        if (!o->row_out && !o->no_picture) {
            Y = malloc((size_t)f.width * f.height * 2), Cb = malloc((size_t)f.width / 2 * f.height * 2);
            Cr = malloc((size_t)f.width / 2 * f.height * 2);
        }
        uint8_t *missing = malloc((size_t)m->rows * m->cols);
        if (!slots || (!o->row_out && !o->no_picture && (!Y || !Cb || !Cr)) || !missing) {
            free(slots), free(Y), free(Cb), free(Cr), free(missing);
            frames = -1;
            break;
        }
        for (int u = b; u < b + nd; ++u) {
            if (sym[u].special) {
                if (f.nspecials < 32) f.specials[f.nspecials++] = u - b;
                continue;
            }
            total = (size_t)(unpack(w, &sym[u], slots + total) - slots);
        }
        total = (size_t)(unpack(w, &sym[xi], slots + total) - slots);
        /* 0/180 degrees: descrambled HP bits of a picture are mostly zero */
        long ones = 0;
        size_t s = 0;
        for (; s + 4 <= total; s += 4) {
            uint32_t x;
            memcpy(&x, slots + s, 4);
            x = (x & 0x01010101) + (x >> 1 & 0x01010101);
            ones += (x * 0x01010101) >> 24;
        }
        for (; s < total; ++s) ones += (slots[s] & 1) + (slots[s] >> 1 & 1);
        long zeros = 2 * (long)total - ones;
        f.hp_zero_fraction = (float)zeros / (2.0f * (float)total);
        if (f.hp_zero_fraction < 0.5f)
            for (s = 0; s < total; ++s) slots[s] ^= 3, f.rot = 2;
        f.slots = slots, f.nslots = (int)total;
        int64_t t1 = now(o);
        info->us[HZ_T_STREAM] += t1 - t0;
        if (!o->no_picture) f.nmissing = hz_decode_picture(m, slots, (int)total, !o->no_conceal, Y, Cb, Cr, missing, o);
        info->us[HZ_T_CODEC] += now(o) - t1;
        f.y = Y, f.cb = Cb, f.cr = Cr, f.missing = missing;
        char name[32];
        snprintf(name, sizeof name, "f%d.slots", frames);
        if (o->dump && (!o->want || o->want(o->ctx, name))) o->dump(o->ctx, name, slots, total);
        if (cb) cb(ctx, &f);
        free(slots), free(Y), free(Cb), free(Cr), free(missing);
        ++frames;
    }
    info->frames = frames;
    free(sym), free(runs);
    return frames;
}
