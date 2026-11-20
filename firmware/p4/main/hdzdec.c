#include "hdzdec.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rom/cache.h"
#include "esp_cache.h"
#include "esp_cpu.h"
#include "driver/jpeg_decode.h"
#include "driver/ppa.h"
#include "esp_heap_caps.h"
#include "esp_rom_crc.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#include "console.h"
#include "hdzrx.h"
#include "iq.h"
#include "lcd.h"
#include "usb.h"

/* At least one whole frame and the next training run (35 ms at 40 MS/s). */
#define WINDOW 1400000

static const char *s_dump = "";

static int want(void *ctx, const char *name)
{
    if (!strcmp(s_dump, "all")) return 1;
    const char *p = strstr(s_dump, name);
    size_t n = strlen(name);
    return p && (p == s_dump || p[-1] == ',') && (p[n] == 0 || p[n] == ',');
}

static void dump(void *ctx, const char *name, const void *d, size_t n)
{
    say("dump %s %u\n", name, (unsigned)n);
    console_base64(d, n);
    say("dump end\n");
}

static void *alloc(size_t n) { return heap_caps_malloc(n, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT); }
/* Internal RAM, leaving 64 KB for everything else; PSRAM otherwise (about twice as slow). */
static void *alloc_fast(size_t n)
{
    return heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL) > n + 65536 ? heap_caps_malloc(n, MALLOC_CAP_INTERNAL) : NULL;
}
/* The codec's strips (30 KB a core at 720p): fast internal RAM (DMA-capable leaves out the slow LP SRAM) when the
 * analog decoder's ring isn't holding it. */
static void *alloc_strip(size_t n)
{
    void *p = heap_caps_malloc(n, MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA);
    return p ? p : alloc(n);
}

static int64_t now_us(void) { return esp_timer_get_time(); }
static void yield(void) { vTaskDelay(1); }

/* The codec's second half on core 1 (the analog decoder's, paused while HDZero decodes), the first here. */
static SemaphoreHandle_t s_go, s_done;
static void (*s_fn)(void *);
static void *s_arg;

static void other_core(void *unused)
{
    for (;;) {
        xSemaphoreTake(s_go, portMAX_DELAY);
        s_fn(s_arg);
        xSemaphoreGive(s_done);
    }
}

static void both(void (*fn)(void *), void *a, void *b)
{
    if (!s_go) {
        s_go = xSemaphoreCreateBinary(), s_done = xSemaphoreCreateBinary();
        xTaskCreatePinnedToCore(other_core, "hdz_core1", 4096, NULL, 9, NULL, 1);
    }
    s_fn = fn, s_arg = b;
    xSemaphoreGive(s_go);
    fn(a);
    xSemaphoreTake(s_done, portMAX_DELAY);
}

static uint8_t *s_lcd;
static bool s_show = true;

static uint8_t clip(float v) { return v < 0 ? 0 : v > 255 ? 255 : (uint8_t)(v + 0.5f); }

/* The frame into the panel's 720x480 packed 4:2:0 (C Y Y a pixel pair; the PPA reads U on even rows), nearest coded
 * pixel, with section 11.2's range expansion. A 16:9 mode is letterboxed in the 4:3 picture (354 rows). */
static void to_lcd(const hz_frame *f)
{
    if (!s_lcd) s_lcd = heap_caps_aligned_calloc(128, 1, 720 * 480 * 3 / 2, MALLOC_CAP_SPIRAM | MALLOC_CAP_DMA);
    if (!s_lcd) return;
    const int W = f->width, H = f->height, rows = f->mode->wide ? 354 : 480, top = (480 - rows) / 2;
    for (int y = 0; y < 480; ++y) {
        uint8_t *o = s_lcd + y * 1080;
        int sy = (y - top) * H / rows;
        bool in = y >= top && y < top + rows;
        const int16_t *c = in ? (y & 1 ? f->cr : f->cb) + sy * (W / 2) : NULL;
        for (int p = 0; p < 360; ++p) {
            if (!in) {
                o[3 * p] = 128, o[3 * p + 1] = o[3 * p + 2] = 0;
                continue;
            }
            int sx0 = (2 * p) * W / 720, sx1 = (2 * p + 1) * W / 720;
            o[3 * p] = clip(1.14f * c[sx0 / 2] + 128);
            o[3 * p + 1] = clip(1.14f * (f->y[sy * W + sx0] - 128) + 129);
            o[3 * p + 2] = clip(1.14f * (f->y[sy * W + sx1] - 128) + 129);
        }
    }
    lcd_still(s_lcd);
}

/* The same picture a row of records at a time, from either core, into one of two frames: the codec's strips never
 * reach PSRAM, only the 518 KB of the frame does, a line once. */
static uint8_t *s_frame[2];
static int s_wr;
static int s_sx0[360], s_sx1[360], s_sx_w;

static inline uint8_t expand(int v, int at) { v = (v * 74711 + (at << 16) + 32768) >> 16; return v < 0 ? 0 : v > 255 ? 255 : (uint8_t)v; }

/* expand() by table: luma 128 + v and chroma v for v in [-512, 511], clamped past that */
static uint8_t s_ey[1024], s_ec[1024];

static inline uint8_t ey(int v) { v += 512 - 128; return s_ey[v < 0 ? 0 : v > 1023 ? 1023 : v]; }
static inline uint8_t ec(int v) { v += 512; return s_ec[v < 0 ? 0 : v > 1023 ? 1023 : v]; }

static int s_half;

static void row_out(void *ctx, const hz_mode *m, int row, const int16_t *y, const int16_t *cb, const int16_t *cr)
{
    uint8_t *frame = s_frame[s_wr];
    const int b = s_half ? 4 : 8, W = 2 * b * m->cols, CW = b * m->cols, H = b * m->rows, rows = m->wide ? 354 : 480, top = (480 - rows) / 2;
    if (s_sx_w != W) {
        for (int p = 0; p < 360; ++p) s_sx0[p] = 2 * p * W / 720, s_sx1[p] = (2 * p + 1) * W / 720;
        for (int v = 0; v < 1024; ++v) s_ey[v] = expand(v - 512, 129), s_ec[v] = expand(v - 512, 128);
        s_sx_w = W;
    }
    /* the output lines whose nearest coded line is in this row's b */
    for (int yo = top + (b * row * rows + H - 1) / H; yo < top + rows && (yo - top) * H / rows < b * row + b; ++yo) {
        int l = (yo - top) * H / rows - b * row;
        const int16_t *yl = y + l * W, *c = (yo & 1 ? cr : cb) + l * CW;
        uint8_t *o = frame + yo * 1080;
        for (int p = 0; p < 360; ++p, o += 3) {
            int a = s_sx0[p], b = s_sx1[p];
            o[0] = ec(c[a >> 1]), o[1] = ey(yl[a]), o[2] = ey(yl[b]);
        }
    }
}

static bool frames_ready(void)
{
    for (int k = 0; k < 2; ++k) {
        if (s_frame[k]) continue;
        s_frame[k] = heap_caps_aligned_alloc(128, 720 * 480 * 3 / 2, MALLOC_CAP_SPIRAM | MALLOC_CAP_DMA);
        if (!s_frame[k]) return false;
        for (int i = 0; i < 720 * 480 * 3 / 2; i += 3) s_frame[k][i] = 128, s_frame[k][i + 1] = s_frame[k][i + 2] = 0;
    }
    return true;
}

static int s_bench, s_jpeg;

/* The frame re-coded as JPEG (AC terms quantised by s_jpeg), then decoded by the P4's JPEG engine: the time each takes. */
static void jpeg_spike(const hz_frame *f)
{
    static jpeg_decoder_handle_t dec;
    static uint8_t *in, *out;
    static size_t in_cap, out_cap;
    if (!dec) {
        const jpeg_decode_engine_cfg_t ec = {.timeout_ms = 500};
        if (jpeg_new_decoder_engine(&ec, &dec) != ESP_OK) {
            say("err jpeg: no decoder engine\n");
            return;
        }
        const jpeg_decode_memory_alloc_cfg_t ic = {.buffer_direction = JPEG_DEC_ALLOC_INPUT_BUFFER};
        const jpeg_decode_memory_alloc_cfg_t oc = {.buffer_direction = JPEG_DEC_ALLOC_OUTPUT_BUFFER};
        in = jpeg_alloc_decoder_mem(512 * 1024, &ic, &in_cap);
        out = jpeg_alloc_decoder_mem(1280 * 720 * 2, &oc, &out_cap);
        if (!in || !out) {
            say("err jpeg: no buffers\n");
            return;
        }
    }
    uint8_t q[64];
    q[0] = 1;
    for (int k = 1; k < 64; ++k) q[k] = (uint8_t)s_jpeg;
    int64_t t0 = esp_timer_get_time();
    const hz_opts jo = {.both = both};
    const hz_slots_t src = hz_frame_slots(f);
    size_t n = hz_jpeg_frame(f->mode, &src, 1, q, q, in, in_cap, &jo);
    int64_t t1 = esp_timer_get_time();
    if (n > in_cap) {
        say("err jpeg: %u bytes, more than %u\n", (unsigned)n, (unsigned)in_cap);
        return;
    }
    const jpeg_decode_cfg_t fmts[2] = {
        {.output_format = JPEG_DECODE_OUT_FORMAT_YUV422},
        {.output_format = JPEG_DECODE_OUT_FORMAT_RGB565, .rgb_order = JPEG_DEC_RGB_ELEMENT_ORDER_BGR, .conv_std = JPEG_YUV_RGB_CONV_STD_BT601}};
    int64_t dt[2] = {-1, -1};
    esp_err_t e[2];
    for (int k = 0; k < 2; ++k) {
        uint32_t got = 0;
        int64_t a = esp_timer_get_time();
        e[k] = jpeg_decoder_process(dec, &fmts[k], in, (uint32_t)n, out, (uint32_t)out_cap, &got);
        dt[k] = esp_timer_get_time() - a;
    }
    say("jpeg frame %d: %u bytes, re-coded in %lld us; engine to YUV422 %lld us (%s), to RGB565 %lld us (%s)\n", f->index,
        (unsigned)n, t1 - t0, dt[0], esp_err_to_name(e[0]), dt[1], esp_err_to_name(e[1]));
    if (!s_show || !frames_ready()) return;
    /* onto the panel: the engine to 4:2:0, the PPA into the letterboxed 720x480 frame (720x360 from row 60) */
    static ppa_client_handle_t ppa;
    if (!ppa) {
        const ppa_client_config_t pc = {.oper_type = PPA_OPERATION_SRM};
        if (ppa_register_client(&pc, &ppa) != ESP_OK) return;
    }
    const jpeg_decode_cfg_t yuv = {.output_format = JPEG_DECODE_OUT_FORMAT_YUV420};
    uint32_t got = 0;
    int64_t a = esp_timer_get_time();
    esp_err_t ed = jpeg_decoder_process(dec, &yuv, in, (uint32_t)n, out, (uint32_t)out_cap, &got);
    int64_t b = esp_timer_get_time();
    const int W = 16 * f->mode->cols, H = 8 * f->mode->rows;
    const ppa_srm_oper_config_t srm = {
        .in = {.buffer = out, .pic_w = W, .pic_h = H, .block_w = W, .block_h = H, .srm_cm = PPA_SRM_COLOR_MODE_YUV420},
        .out = {.buffer = s_frame[s_wr], .buffer_size = 720 * 480 * 3 / 2, .pic_w = 720, .pic_h = 480, .block_offset_y = 60,
                .srm_cm = PPA_SRM_COLOR_MODE_YUV420},
        .scale_x = 720.0f / W, .scale_y = 360.0f / H, .mode = PPA_TRANS_MODE_BLOCKING};
    esp_err_t ep = ed == ESP_OK ? ppa_do_scale_rotate_mirror(ppa, &srm) : ed;
    int64_t c = esp_timer_get_time();
    if (ep == ESP_OK) {
        if (f->index == 0 && want(NULL, "lcd")) dump(NULL, "lcd", s_frame[s_wr], 720 * 480 * 3 / 2);
        lcd_still(s_frame[s_wr]), s_wr ^= 1;
    }
    say("jpeg frame %d shown: engine to 4:2:0 %lld us, PPA %lld us (%s); %lld us from slots to panel\n", f->index, b - a, c - b,
        esp_err_to_name(ep), (t1 - t0) + (c - a));
}

/* One row of records (the middle one) decoded again and again from internal RAM: cycles a record to unpack the terms
 * alone, with the 8x8 IDCT, and with the 4x4 one. */
static void bench(const hz_frame *f)
{
    const hz_mode *m = f->mode;
    const int rec = 2 * m->luma + 2 * m->chroma, row = m->rows / 2, reps = 20;
    /* on the console task's stack, which is internal RAM: the row as bytes, or as its stretch of the two planes */
    uint8_t slots[62 * 90];
    uint32_t hp[62 * 90 * 2 / 32 + 4], lp[62 * 90 * 2 / 32 + 4];
    int16_t strip[256];
    const int n = rec * m->cols, s0 = n * row;
    if ((size_t)n > sizeof slots) {
        say("err bench: mode too wide\n");
        return;
    }
    hz_slots_t src = {NULL, NULL, NULL, n};
    if (f->slots) {
        memcpy(slots, f->slots + s0, (size_t)n), src.slots = slots;
    } else {
        for (int i = 0; i < (2 * n + 31) / 32 + 2; ++i) {
            int bit = 2 * s0 + 32 * i, w = bit >> 5, o = bit & 31;
            hp[i] = o ? f->hp[w] << o | f->hp[w + 1] >> (32 - o) : f->hp[w];
            lp[i] = o ? f->lp[w] << o | f->lp[w + 1] >> (32 - o) : f->lp[w];
        }
        src.hp = hp, src.lp = lp;
    }
    uint32_t c[5];
    const int sizes[5] = {0, 8, 4, -1, -2};
    for (int k = 0; k < 5; ++k) {
        hz_bench_row(m, &src, sizes[k], 1, strip);
        uint32_t t0 = esp_cpu_get_cycle_count();
        hz_bench_row(m, &src, sizes[k], reps, strip);
        c[k] = (esp_cpu_get_cycle_count() - t0) / (reps * m->cols);
    }
    say("bench row %d (%s): block bits %lu, plus 4 clears %lu\n", row, f->slots ? "bytes" : "planes", (unsigned long)c[3], (unsigned long)c[4]);
    {
        /* the core itself: a dependent multiply-add chain, independent adds, and loads from the stack */
        volatile uint32_t sink;
        uint32_t x = 1, y = 0, z = 0, t0 = esp_cpu_get_cycle_count();
        for (int i = 0; i < 100000; ++i) x = x * 3 + (uint32_t)i;
        uint32_t t1 = esp_cpu_get_cycle_count();
        for (int i = 0; i < 100000; ++i) y += (uint32_t)i, z ^= (uint32_t)i << 1;
        uint32_t t2 = esp_cpu_get_cycle_count(), s = 0;
        for (int k = 0; k < 20; ++k)
            for (int i = 0; i < (int)sizeof slots; ++i) s += slots[i];
        uint32_t t3 = esp_cpu_get_cycle_count();
        sink = x + y + z + s;
        (void)sink;
        say("bench core: mul-add chain %.2f, add pair %.2f cycles an iteration, byte loads %.2f cycles each\n",
            (t1 - t0) / 1e5, (t2 - t1) / 1e5, (t3 - t2) / (20.0 * sizeof slots));
    }
    say("bench row %d: cycles a record: terms %lu, 8x8 %lu, 4x4 %lu; a frame on one core at %d MHz: %.1f, %.1f, %.1f ms\n", row,
        (unsigned long)c[0], (unsigned long)c[1], (unsigned long)c[2], CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ,
        c[0] * (double)m->rows * m->cols / CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ / 1e3, c[1] * (double)m->rows * m->cols / CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ / 1e3,
        c[2] * (double)m->rows * m->cols / CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ / 1e3);
}

/* The JPEG pipeline: the cores re-code a frame into one of two buffers while a task of its own has the engine decode
 * the other to 4:2:0, the PPA put it into the panel's frame, and the LCD show it. */
#define JBUFS 2
static jpeg_decoder_handle_t s_jdec;
static ppa_client_handle_t s_jppa;
static uint8_t *s_jin[JBUFS], *s_jout;
static size_t s_jin_cap, s_jout_cap, s_jlen[JBUFS];
static const hz_mode *s_jmode[JBUFS];
static QueueHandle_t s_jfull, s_jfree;
static volatile int s_jshown;

static void jpeg_show_task(void *arg)
{
    for (;;) {
        int k;
        xQueueReceive(s_jfull, &k, portMAX_DELAY);
        const jpeg_decode_cfg_t yuv = {.output_format = JPEG_DECODE_OUT_FORMAT_YUV420};
        uint32_t got = 0;
        const int W = 16 * s_jmode[k]->cols, H = 8 * s_jmode[k]->rows;
        if (jpeg_decoder_process(s_jdec, &yuv, s_jin[k], (uint32_t)s_jlen[k], s_jout, (uint32_t)s_jout_cap, &got) == ESP_OK) {
            const ppa_srm_oper_config_t srm = {
                .in = {.buffer = s_jout, .pic_w = W, .pic_h = H, .block_w = W, .block_h = H, .srm_cm = PPA_SRM_COLOR_MODE_YUV420},
                .out = {.buffer = s_frame[s_wr], .buffer_size = 720 * 480 * 3 / 2, .pic_w = 720, .pic_h = 480, .block_offset_y = 60,
                        .srm_cm = PPA_SRM_COLOR_MODE_YUV420},
                .scale_x = 720.0f / W, .scale_y = 360.0f / H, .mode = PPA_TRANS_MODE_BLOCKING};
            if (ppa_do_scale_rotate_mirror(s_jppa, &srm) == ESP_OK) lcd_still(s_frame[s_wr]), s_wr ^= 1, ++s_jshown;
        }
        xQueueSend(s_jfree, &k, portMAX_DELAY);
    }
}

static bool jpeg_ready(void)
{
    if (s_jfull) return true;
    if (!frames_ready()) return false;
    const jpeg_decode_engine_cfg_t ec = {.timeout_ms = 500};
    const ppa_client_config_t pc = {.oper_type = PPA_OPERATION_SRM};
    if (jpeg_new_decoder_engine(&ec, &s_jdec) != ESP_OK || ppa_register_client(&pc, &s_jppa) != ESP_OK) return false;
    const jpeg_decode_memory_alloc_cfg_t ic = {.buffer_direction = JPEG_DEC_ALLOC_INPUT_BUFFER};
    const jpeg_decode_memory_alloc_cfg_t oc = {.buffer_direction = JPEG_DEC_ALLOC_OUTPUT_BUFFER};
    for (int k = 0; k < JBUFS; ++k)
        if (!(s_jin[k] = jpeg_alloc_decoder_mem(512 * 1024, &ic, &s_jin_cap))) return false;
    if (!(s_jout = jpeg_alloc_decoder_mem(1280 * 720 * 3 / 2, &oc, &s_jout_cap))) return false;
    s_jfree = xQueueCreate(JBUFS, sizeof(int));
    for (int k = 0; k < JBUFS; ++k) xQueueSend(s_jfree, &k, 0);
    s_jfull = xQueueCreate(JBUFS, sizeof(int));
    xTaskCreatePinnedToCore(jpeg_show_task, "hdz_show", 4096, NULL, 8, NULL, 0);
    return true;
}

/* Re-codes a frame into a free buffer and queues it for the panel; false if it didn't fit. */
static bool jpeg_frame(const hz_mode *m, const hz_slots_t *src)
{
    uint8_t q[64];
    q[0] = 1;
    for (int k = 1; k < 64; ++k) q[k] = (uint8_t)(s_jpeg ? s_jpeg : 2);
    int k;
    xQueueReceive(s_jfree, &k, portMAX_DELAY);
    const hz_opts jo = {.both = both};
    s_jlen[k] = hz_jpeg_frame(m, src, 1, q, q, s_jin[k], s_jin_cap, &jo);
    s_jmode[k] = m;
    if (s_jlen[k] > s_jin_cap) {
        xQueueSend(s_jfree, &k, 0);
        return false;
    }
    xQueueSend(s_jfull, &k, portMAX_DELAY);
    return true;
}

/* loop=N: each frame's slots kept, then all re-coded and shown N times over, for the pipeline's rate */
#define LOOP_FRAMES 4
static int s_loop, s_ncached;
static hz_slots_t s_cached[LOOP_FRAMES];
static const hz_mode *s_cached_m[LOOP_FRAMES];

static void play_loop(void)
{
    if (!s_ncached || !jpeg_ready()) {
        say("err play: no frames or no JPEG pipeline\n");
        return;
    }
    int shown0 = s_jshown, n = 0;
    int64_t t0 = esp_timer_get_time();
    for (int r = 0; r < s_loop; ++r)
        for (int i = 0; i < s_ncached; ++i) n += jpeg_frame(s_cached_m[i], &s_cached[i]);
    /* the last ones through the engine */
    for (int k = 0; k < JBUFS; ++k) {
        int b;
        xQueueReceive(s_jfree, &b, pdMS_TO_TICKS(500));
        xQueueSend(s_jfree, &b, 0);
    }
    int64_t dt = esp_timer_get_time() - t0;
    say("play: %d frames re-coded, %d shown in %lld ms: %.1f fps\n", n, s_jshown - shown0, dt / 1000, (s_jshown - shown0) * 1e6 / dt);
    for (int i = 0; i < s_ncached; ++i)
        heap_caps_free((void *)s_cached[i].slots), heap_caps_free((void *)s_cached[i].hp), heap_caps_free((void *)s_cached[i].lp);
    s_ncached = 0;
}

static int s_live, s_live_frames, s_live_dropped;

static void on_frame(void *ctx, const hz_frame *f)
{
    if (s_live) {
        const hz_slots_t src = hz_frame_slots(f);
        if ((f->slots || f->hp) && jpeg_frame(f->mode, &src)) ++s_live_frames;
        else ++s_live_dropped;
        return;
    }
    if (s_loop && (f->slots || f->hp) && s_ncached < LOOP_FRAMES) {
        hz_slots_t c = {NULL, NULL, NULL, f->nslots};
        if (f->slots) {
            uint8_t *b = heap_caps_malloc((size_t)f->nslots, MALLOC_CAP_SPIRAM);
            if (b) memcpy(b, f->slots, (size_t)f->nslots), c.slots = b;
        } else {
            size_t bytes = ((size_t)2 * f->nslots + 31) / 32 * 4 + 12;
            uint32_t *h = heap_caps_malloc(bytes, MALLOC_CAP_SPIRAM), *l = heap_caps_malloc(bytes, MALLOC_CAP_SPIRAM);
            if (h && l) memcpy(h, f->hp, bytes), memcpy(l, f->lp, bytes), c.hp = h, c.lp = l;
            else heap_caps_free(h), heap_caps_free(l);
        }
        if (c.slots || c.hp) s_cached[s_ncached] = c, s_cached_m[s_ncached++] = f->mode;
        return;
    }
    if (s_bench && f->index == 0) bench(f);
    if (s_jpeg) jpeg_spike(f);
    if (s_show && f->index == 0 && !s_jpeg) {
        if (f->y) to_lcd(f);
        else lcd_still(s_frame[s_wr]), s_wr ^= 1;
    }
    char sp[160];
    int o = 0;
    for (int i = 0; i < f->nspecials && o < (int)sizeof sp - 8; ++i) o += snprintf(sp + o, sizeof sp - o, "%s%d", i ? ", " : "", f->specials[i]);
    sp[o] = 0;
    static char line[512];
    int n = snprintf(line, sizeof line, "hdz frame {\"index\": %d, \"mode\": \"%s\", \"width\": %d, \"height\": %d, \"o0\": %d, \"rot\": %d, "
        "\"hp_zero_fraction\": %.4f, \"nslots\": %d, \"gap\": %d, \"concealed\": %d, \"specials\": [%s]}\n", f->index, f->mode->name,
        f->width, f->height, f->o0, f->rot, (double)f->hp_zero_fraction, f->nslots, f->gap, f->nmissing, sp);
    host_write(line, n < (int)sizeof line ? n : (int)sizeof line - 1);
}

static char s_mode[16];
static int s_ref_runs, s_no_gap, s_force, s_words;

static void run(int frames, size_t window, int conceal);

/* Invalidates the cache over ring words [a, b) (indices in the ring, a < b), widened to whole 128-byte lines: the CPU
 * never writes the ring, so a line the DMA is still filling is only read again later. */
static void ring_sync(uint16_t *ring, uint32_t a, uint32_t b)
{
    uintptr_t lo = (uintptr_t)(ring + a) & ~(uintptr_t)127, hi = ((uintptr_t)(ring + b) + 127) & ~(uintptr_t)127;
    esp_cache_msync((void *)lo, hi - lo, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
}

/* Parses up to w a chunk at a time while the L2 cache loads the next chunk from PSRAM, as the parse otherwise
 * waits on every line it reads. Chunks divide the ring, so none wraps. */
#define PRELOAD_WORDS 8192u
static int feed_preloaded(hz_stream *st, uint16_t *ring, uint32_t words, uint32_t w)
{
    bool pre = false;
    uint32_t autoload = 0;
    int err = 0;
    while (!err && st->next != w) {
        uint32_t to = st->next + PRELOAD_WORDS - (st->next & (PRELOAD_WORDS - 1));
        if (to - st->next > w - st->next) to = w;
        if (pre) {
            while (!Cache_L2_Cache_Preload_Done()) {}
            Cache_End_L2_Cache_Preload(autoload);
            pre = false;
        }
        if (to != w) {
            uint32_t n = w - to < PRELOAD_WORDS ? w - to : PRELOAD_WORDS;
            autoload = Cache_Start_L2_Cache_Preload((uint32_t)(ring + (to & (words - 1))), n * 2, 0);
            pre = true;
        }
        err = hz_stream_feed(st, to);
    }
    if (pre) {
        while (!Cache_L2_Cache_Preload_Done()) {}
        Cache_End_L2_Cache_Preload(autoload);
    }
    return err;
}

/* hdz live [seconds]: the Nano's slots stream (hdz_top build 9) received without a break into a ring, parsed as it
 * arrives, and the newest complete frame re-coded and shown through the JPEG pipeline each time it's free; a line a
 * second of what got through and what the parse costs. */
static void live(int seconds)
{
    uint16_t *ring;
    size_t words;
    if (!jpeg_ready()) {
        say("err hdz live: no JPEG pipeline\n");
        return;
    }
    if (!iq_ring_start(&ring, &words)) return;
    s_live = 1, s_live_frames = s_live_dropped = 0, s_jpeg = s_jpeg ? s_jpeg : 2, s_show = true;
    hz_stream st;
    hz_stream_init(&st, ring, (uint32_t)words - 1, 0);
    st.latest = 1;
    hz_opts o = {.mode = s_mode[0] ? s_mode : NULL, .no_picture = 1, .now_us = now_us};
    int64_t t0 = esp_timer_get_time(), last = t0, end = t0 + (int64_t)seconds * 1000000, parse_us = 0;
    int frames0 = 0, shown0 = s_jshown, err = 0;
    uint32_t words0 = 0, behind = 0;
    while (!err && esp_timer_get_time() < end) {
        uint32_t w = iq_ring_written();
        if (w == st.next) {
            vTaskDelay(1);
            continue;
        }
        /* more than the ring behind: start again from what's there */
        if (w - st.next > words - 65536) {
            ++behind;
            hz_stream_free(&st);
            hz_stream_init(&st, ring, (uint32_t)words - 1, w - (uint32_t)(words / 2));
            st.latest = 1;
        }
        /* the DMA wrote these behind the cache */
        uint32_t a = st.next & (words - 1), b = w & (words - 1);
        if (a < b) ring_sync(ring, a, b);
        else {
            ring_sync(ring, a, (uint32_t)words);
            if (b) ring_sync(ring, 0, b);
        }
        int64_t p0 = esp_timer_get_time();
        if (feed_preloaded(&st, ring, (uint32_t)words, w) < 0) err = 1;
        parse_us += esp_timer_get_time() - p0;
        if (!err && hz_stream_frames(&st, w - (uint32_t)words + 65536, &o, NULL, on_frame, NULL) < 0) err = 1;
        int64_t now = esp_timer_get_time();
        if (now - last >= 1000000) {
            /* the parse's cost follows how much of the bus is idle, so a sample of the last 4096 words */
            int idle = 0;
            for (uint32_t k = w - 4096; k != w; ++k) idle += ring[k & (words - 1)] == 0x0101;
            say("live: %.1f fps, %d frames re-coded, %d shown, %d passed over, %d dropped; %.1f M words/s, %d%% idle, parse %.0f%% of a core\n",
                (s_live_frames - frames0) * 1e6 / (now - last), s_live_frames, s_jshown - shown0, st.skipped, s_live_dropped,
                (w - words0) / (double)(now - last), idle * 100 / 4096, 100.0 * parse_us / (now - last));
            last = now, frames0 = s_live_frames, words0 = w, parse_us = 0;
        }
    }
    iq_ring_stop();
    hz_stream_free(&st);
    s_live = 0;
    if (err) say("err hdz live: no memory\n");
    say("ok hdz live frames=%d shown=%d passed=%d dropped=%d behind=%u s=%lld\n", s_live_frames, s_jshown - shown0,
        st.skipped, s_live_dropped, (unsigned)behind, (esp_timer_get_time() - t0) / 1000000);
}

static void run(int frames, size_t window, int conceal)
{
    size_t n, cap;
    const uint16_t *raw = iq_samples(&n);
    uint8_t *buf = (uint8_t *)iq_buffer(&cap);
    if (!raw || !n || !buf) {
        say("err hdz run: no samples (iq grab, or hdz upload)\n");
        return;
    }
    if (n > window) n = window;
    size_t used = ((const uint8_t *)raw - buf) + (n * 2 + 127) / 128 * 128;
    hz_opts o = {.dump = dump, .want = want, .alloc = alloc, .alloc_fast = s_words == IQ_SLOTS ? alloc_strip : alloc_fast, .release = heap_caps_free, .now_us = now_us, .yield = yield, .both = both,
                 .row_out = frames_ready() ? row_out : NULL, .half = s_half, .no_picture = s_jpeg || s_loop,
                 .max_frames = frames, .no_conceal = !conceal,
                 .mode = s_mode[0] ? s_mode : NULL, .ref_runs = s_ref_runs, .no_gap = s_no_gap, .force = s_force};
    if (used < cap) o.y_buf = (hz_cf *)(buf + used), o.y_cap = (cap - used) / sizeof(hz_cf);
    size_t free_before = heap_caps_get_free_size(MALLOC_CAP_SPIRAM), internal = heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL);
    hz_info info;
    int64_t t0 = esp_timer_get_time();
    iq_pause_decoder();
    iq_buffer_hold(true);
    /* words: the Nano's per-symbol spectra (NANO_HDZ) or stage B's slots rather than raw I/Q */
    int got = s_words == IQ_SLOTS ? hz_receive_slots(raw, n, &o, &info, on_frame, NULL)
            : s_words ? hz_receive_symbols((uint16_t *)raw, n, &o, &info, on_frame, NULL) : hz_receive(raw, n, 40e6, &o, &info, on_frame, NULL);
    if (s_loop && got > 0) play_loop();
    iq_buffer_hold(false);
    iq_resume_decoder();
    int64_t total = esp_timer_get_time() - t0;
    if (got < 0) {
        say("err hdz run: no memory (%u bytes of PSRAM free)\n", (unsigned)free_before);
        return;
    }
    char runs[HZ_MAX_RUNS * 16 + 4], ms[256];
    int p = 0;
    for (int i = 0; i < info.nruns; ++i) p += snprintf(runs + p, sizeof runs - p, "%s[%d, %d]", i ? ", " : "", info.runs[i][0], info.runs[i][1]);
    runs[p] = 0;
    p = 0;
    for (int i = 0; i < HZ_T_N; ++i) p += snprintf(ms + p, sizeof ms - p, "%s\"%s\": %.1f", i ? ", " : "", hz_stage_names[i], info.us[i] / 1e3);
    static char line[768];
    int len = snprintf(line, sizeof line, "hdz info {\"samples\": %u, \"unsettled\": 0, \"start\": %d, \"cfo_hz\": %.3f, \"cp_ratio\": %.4f, \"whole_bins\": %d, \"nsym\": %d, "
        "\"frames\": %d, \"runs\": [%s], \"ms\": {%s, \"total\": %.1f}, \"psram_free\": %u, \"internal_block\": %u}\n",
        (unsigned)n, info.start, info.cfo_hz, (double)info.cp_ratio, info.whole_bins, info.nsym, got, runs, ms, total / 1e3,
        (unsigned)free_before, (unsigned)internal);
    if (s_live) return;
    host_write(line, len < (int)sizeof line ? len : (int)sizeof line - 1);
    say("ok hdz run frames=%d cp=%.2f cfo=%.0f ms=%lld\n", got, (double)info.cp_ratio, info.cfo_hz, total / 1000);
}

static void upload(size_t n)
{
    size_t cap;
    uint8_t *buf = (uint8_t *)iq_buffer(&cap);
    if (!buf || n == 0 || n * 2 > cap) {
        say("err hdz upload: 1..%u samples\n", (unsigned)(cap / 2));
        return;
    }
    /* The analog decoder stays paused until hdz run (or iq resume): it corrupts the buffer while it runs. */
    iq_pause_decoder();
    say("ok upload ready %u\n", (unsigned)n);
    size_t got = 0, want = n * 2;
    int64_t t0 = esp_timer_get_time();
    iq_buffer_hold(true);
    /* A read can return 0 before its timeout (a stale wake-up), so give up only after 3 s without data. */
    int64_t last = t0;
    while (got < want && esp_timer_get_time() - last < 3000000) {
        /* USB only: host_read takes UART bytes first, and stray ones there were spliced into the upload. */
        size_t r = usb_console_read(buf + got, want - got, 100);
        if (r) got += r, last = esp_timer_get_time();
    }
    if (got < want) {
        iq_buffer_hold(false);
        say("err hdz upload: %u of %u bytes\n", (unsigned)got, (unsigned)want);
        return;
    }
    iq_set_samples(n);
    iq_buffer_hold(false);
    say("ok upload %u samples in %lld ms crc=%08lx\n", (unsigned)n, (esp_timer_get_time() - t0) / 1000,
        (unsigned long)esp_rom_crc32_le(0, buf, want));
}

/* hdz upload N | hdz run [frames=N] [window=N] [conceal=0|1] [dump=all|a,b] [show=0|1]
 * [mode=720p60|540p90|1080p30|960x720p60, else detected] [runs=hdzrx|ref] [gap=0|1] [force=1: decode under CP 1.8x] [src=nano|slots: the buffer holds the Nano's spectra or stage B's slots] [half=1: slots at half size] [bench=1: time a row] | hdz decode [samples] [same
 * options, and wide=1 for the C5's wide filter] | hdz show off. The first frame stays on the LCD until hdz show off. */
bool hdzdec_command(int argc, char **argv)
{
    const char *sub = argc > 1 ? argv[1] : "";
    if (!strcmp(sub, "show") && argc > 2 && !strcmp(argv[2], "off")) {
        lcd_hold(false);
        say("ok hdz show off\n");
        return true;
    }
    if (!strcmp(sub, "upload") && argc > 2) {
        upload(strtoul(argv[2], NULL, 10));
        return true;
    }
    if (!strcmp(sub, "live")) {
        live(argc > 2 ? atoi(argv[2]) : 10);
        return true;
    }
    if (strcmp(sub, "run") && strcmp(sub, "decode")) return false;
    int frames = 1, conceal = 1, first = 2, wide = 0;
    size_t window = WINDOW, grab = WINDOW;
    if (!strcmp(sub, "decode") && argc > 2 && strchr(argv[2], '=') == NULL) grab = strtoul(argv[2], NULL, 10), first = 3;
    s_dump = "";
    s_show = true;
    s_mode[0] = 0;
    s_ref_runs = s_no_gap = s_force = s_words = s_bench = s_half = s_jpeg = s_loop = 0;
    for (int i = first; i < argc; ++i) {
        if (!strncmp(argv[i], "frames=", 7)) frames = atoi(argv[i] + 7);
        else if (!strncmp(argv[i], "window=", 7)) window = strtoul(argv[i] + 7, NULL, 10);
        else if (!strncmp(argv[i], "conceal=", 8)) conceal = atoi(argv[i] + 8);
        else if (!strncmp(argv[i], "dump=", 5)) s_dump = argv[i] + 5;
        else if (!strncmp(argv[i], "show=", 5)) s_show = atoi(argv[i] + 5);
        else if (!strncmp(argv[i], "wide=", 5)) wide = atoi(argv[i] + 5);
        else if (!strncmp(argv[i], "mode=", 5)) strlcpy(s_mode, argv[i] + 5, sizeof s_mode);
        else if (!strncmp(argv[i], "runs=", 5)) s_ref_runs = !strcmp(argv[i] + 5, "ref");
        else if (!strncmp(argv[i], "gap=", 4)) s_no_gap = !atoi(argv[i] + 4);
        else if (!strncmp(argv[i], "force=", 6)) s_force = atoi(argv[i] + 6);
        else if (!strncmp(argv[i], "bench=", 6)) s_bench = atoi(argv[i] + 6);
        else if (!strncmp(argv[i], "half=", 5)) s_half = atoi(argv[i] + 5);
        else if (!strncmp(argv[i], "jpeg=", 5)) s_jpeg = atoi(argv[i] + 5);
        else if (!strncmp(argv[i], "loop=", 5)) s_loop = atoi(argv[i] + 5);
        else if (!strncmp(argv[i], "src=", 4)) s_words = !strcmp(argv[i] + 4, "nano") ? IQ_SPECTRA : !strcmp(argv[i] + 4, "slots") ? IQ_SLOTS : IQ_RAW;
    }
    if (strcmp(sub, "decode")) {
        run(frames, window, conceal);
        return true;
    }
    /* Analog decoding is noise while HDZero is on air, and sharing the cores doubles the burst's time. */
    if (iq_grab((int)grab, wide && !s_words, true, s_words)) run(frames, window, conceal);
    iq_resume_decoder();
    return true;
}
