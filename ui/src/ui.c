#include "ui.h"

#include <stddef.h>

#include "icons.h"

#define BG RGB565(0, 0, 0)
#define FG RGB565(0xf2, 0xf2, 0xf2)
#define DIM RGB565(0x8a, 0x8d, 0x96)
#define FAINT RGB565(0x3a, 0x3c, 0x42)
#define BUTTON RGB565(0x26, 0x27, 0x2c)
#define BUTTON_EDGE RGB565(0x44, 0x46, 0x4d)
#define BUTTON_PRESSED RGB565(0x55, 0x58, 0x61)
#define BUTTON_CURRENT RGB565(0x1f, 0x4e, 0x7a)
#define CURRENT_EDGE RGB565(0x5a, 0xa9, 0xf0)
#define GOOD RGB565(0x4c, 0xc9, 0x6a)
#define FAIR RGB565(0xe8, 0xb3, 0x3a)
#define POOR RGB565(0xe5, 0x53, 0x4b)
#define DIGITAL RGB565(0x5a, 0xa9, 0xf0)

#define LEVEL_EMPTY 15
#define LEVEL_FULL 55
#define RADIUS 12
#define EDGE 2
/* The signal history: a bar every HISTORY_MS, BAR_W wide with a pixel between. */
#define HISTORY_MS 200
#define HISTORY_BAR_W 2
#define REDRAW_TICKS 1
#define HISTORY 48

static const char BANDS[] = "RABEFL";
static const char *const BAND_NAMES[] = {"R", "A", "B", "E", "F", "L"};
#define BAND_COUNT 6
static const uint16_t CHANNEL_MHZ[6][8] = {
    {5658, 5695, 5732, 5769, 5806, 5843, 5880, 5917},
    {5865, 5845, 5825, 5805, 5785, 5765, 5745, 5725},
    {5733, 5752, 5771, 5790, 5809, 5828, 5847, 5866},
    {5705, 5685, 5665, 5645, 5885, 5905, 5925, 5945},
    {5740, 5760, 5780, 5800, 5820, 5840, 5860, 5880},
    {5362, 5399, 5436, 5473, 5510, 5547, 5584, 5621},
};

typedef enum { SCREEN_MAIN, SCREEN_PICKER } screen_t;

/* A touchable rectangle in panel coordinates; id names what it does on its screen. */
typedef struct {
    int x, y, w, h, id;
} button_t;

/* Ids: the channel button, the switch between picker views, band b's tab as BUTTON_BAND + b, a band's channel n as
 * BUTTON_CHANNEL + band * 8 + n. */
enum { BUTTON_NONE = -1, BUTTON_TUNE = 0, BUTTON_VIEW = 1, BUTTON_BAND = 2, BUTTON_CHANNEL = 16 };

typedef enum { PICKER_ROWS, PICKER_SPECTRUM } picker_t;

static ui_state_t s_state;
static screen_t s_screen;
static picker_t s_picker = PICKER_ROWS;
/* The band the rows picker shows, which may not be the tuned one. */
static int s_pick_band;
static int8_t s_history[HISTORY];
/* Each channel's levels over the last few seconds, a sample every HISTORY_MS while a menu scans it; kept between
 * menus, -128 where the channel wasn't read. */
#define CH_HISTORY 60
static int8_t s_ch_history[48][CH_HISTORY];
static int s_ch_head;
static bool s_ch_ready;
static int s_history_head;
static uint32_t s_history_ms;
static bool s_have_state, s_dirty = true;
/* Only the main screen's signal history moved since the last draw; and what the next draw redraws, and the rows it did. */
static bool s_history_dirty, s_draw_all, s_draw_history;
static int s_drawn_y0, s_drawn_y1;
/* The button held down, and whether the touch is still on it. */
static int s_down_id = BUTTON_NONE;
static bool s_down, s_on_button;

static int band_of(const char *channel)
{
    for (int b = 0; BANDS[b]; ++b)
        if (BANDS[b] == channel[0]) return b;
    return -1;
}

static int number_of(const char *channel)
{
    int n = channel[1] - '1';
    return n >= 0 && n < 8 && !channel[2] ? n : -1;
}

uint16_t ui_channel_mhz(const char *channel)
{
    int b = band_of(channel), n = number_of(channel);
    return b >= 0 && n >= 0 ? CHANNEL_MHZ[b][n] : 0;
}

static bool same_state(const ui_state_t *a, const ui_state_t *b)
{
    for (int i = 0; i < 4; ++i)
        if (a->channel[i] != b->channel[i]) return false;
    return a->mhz == b->mhz && a->decoding == b->decoding && a->locked == b->locked && a->usb == b->usb &&
           a->mode == b->mode && a->hdz_format == b->hdz_format && a->console == b->console &&
           a->touch_off == b->touch_off && a->recording == b->recording && a->sd_card == b->sd_card;
}

/* The bar height, 0 to 100, for the signal now: the analog level or HDZero's link quality, 0 without lock. */
static int signal_now(const ui_state_t *s)
{
    if (!s->locked) return 0;
    int v = s->mode == UI_HDZERO ? s->link_quality : (s->level - LEVEL_EMPTY) * 100 / (LEVEL_FULL - LEVEL_EMPTY);
    return v < 1 ? 1 : v > 100 ? 100 : v;
}

bool ui_update(const ui_state_t *now, uint32_t ms)
{
    if (!s_have_state || !same_state(now, &s_state)) s_dirty = true;
    s_state = *now;
    s_have_state = true;
    if ((uint32_t)(ms - s_history_ms) >= HISTORY_MS) {
        s_history_ms = ms;
        s_history[s_history_head] = (int8_t)signal_now(now);
        s_history_head = (s_history_head + 1) % HISTORY;
        if (!s_ch_ready) {
            for (int i = 0; i < 48; ++i)
                for (int k = 0; k < CH_HISTORY; ++k) s_ch_history[i][k] = -128;
            s_ch_ready = true;
        }
        bool scanned = false;
        for (int i = 0; i < 48; ++i) {
            s_ch_history[i][s_ch_head] = now->levels[i];
            scanned |= now->levels[i] != -128;
        }
        s_ch_head = (s_ch_head + 1) % CH_HISTORY;
        /* A sample every HISTORY_MS, drawn as it comes (REDRAW_TICKS 1) as one narrow bar or column. */
        static unsigned ticks;
        if (++ticks % REDRAW_TICKS == 0) {
            if (scanned) s_dirty = true;
            else if (s_screen == SCREEN_MAIN) s_history_dirty = true;
        }
    }
    s_draw_all = s_dirty;
    s_draw_history = s_history_dirty && s_screen == SCREEN_MAIN;
    s_dirty = s_history_dirty = false;
    return s_draw_all || s_draw_history;
}

ui_layout_t ui_layout(void)
{
    return s_screen == SCREEN_PICKER ? UI_LAYOUT_FULL : UI_LAYOUT_STRIP;
}

static int s_strip_x = 0;

void ui_set_strip_left(bool left)
{
    int x = left ? 0 : UI_PIC_W;
    if (x != s_strip_x) s_dirty = true;
    s_strip_x = x;
}

int ui_strip_x(void)
{
    return s_strip_x;
}

int ui_picture_x(void)
{
    return s_strip_x ? 0 : UI_STRIP_W;
}

/* Layout, in panel coordinates. */
#define SX (s_strip_x + 12)
#define SW (UI_STRIP_W - 24)

/* A console takes over control, and switched-off touch does the same: nothing on screen is touchable then. */
static bool touch_locked(void)
{
    return s_state.console || s_state.touch_off;
}

/* The spectrum: every band on one frequency axis, L shifted down by SPEC_L_SHIFT so it fits the same width. */
#define SPEC_X 52
#define SPEC_W (UI_W - SPEC_X - 8)
#define SPEC_MHZ0 5632
#define SPEC_MHZ1 5958
#define SPEC_L_SHIFT 300
#define SPEC_AXIS_H 44
#define SPEC_ROW_H ((UI_H - SPEC_AXIS_H - 6) / BAND_COUNT)
/* A channel's bump reaches SPEC_HALF_MHZ either side of its centre, about an analog signal's occupied width. */
#define SPEC_HALF_MHZ 17

static int spec_mhz(int band, int n)
{
    return CHANNEL_MHZ[band][n] + (BANDS[band] == 'L' ? SPEC_L_SHIFT : 0);
}

static int spec_x(int mhz)
{
    return SPEC_X + (mhz - SPEC_MHZ0) * SPEC_W / (SPEC_MHZ1 - SPEC_MHZ0);
}

static int spec_row_y(int band)
{
    return SPEC_AXIS_H + band * SPEC_ROW_H;
}

#define ROWS_BAND_H 80
#define ROWS_CH_Y (12 + ROWS_BAND_H + 12)

static int buttons(button_t *out)
{
    int n = 0, band = band_of(s_state.channel);
    band = band < 0 ? 0 : band;
    if (s_screen == SCREEN_MAIN) {
        out[n++] = (button_t){SX, 12, SW, 128, BUTTON_TUNE};
    } else if (s_picker == PICKER_ROWS) {
        int gap = 8, bw = (UI_W - 24 - ROWS_BAND_H - BAND_COUNT * gap) / BAND_COUNT;
        for (int b = 0; b < BAND_COUNT; ++b) out[n++] = (button_t){12 + b * (bw + gap), 12, bw, ROWS_BAND_H, BUTTON_BAND + b};
        out[n++] = (button_t){UI_W - 12 - ROWS_BAND_H, 12, ROWS_BAND_H, ROWS_BAND_H, BUTTON_VIEW};
        int cw = (UI_W - 24 - 7 * gap) / 8;
        for (int i = 0; i < 8; ++i)
            out[n++] = (button_t){12 + i * (cw + gap), ROWS_CH_Y, cw, UI_H - 12 - ROWS_CH_Y, BUTTON_CHANNEL + s_pick_band * 8 + i};
    } else {
        /* Each channel owns its bump, split at the midpoint where it overlaps a neighbour in the same band. */
        int half = SPEC_HALF_MHZ * SPEC_W / (SPEC_MHZ1 - SPEC_MHZ0);
        for (int b = 0; b < BAND_COUNT; ++b)
            for (int i = 0; i < 8; ++i) {
                int x = spec_x(spec_mhz(b, i)), x0 = x - half, x1 = x + half;
                for (int k = 0; k < 8; ++k) {
                    int o = spec_x(spec_mhz(b, k)), mid = (x + o) / 2;
                    if (o < x && mid > x0) x0 = mid;
                    if (o > x && mid < x1) x1 = mid;
                }
                out[n++] = (button_t){x0, spec_row_y(b), x1 - x0, SPEC_ROW_H, BUTTON_CHANNEL + b * 8 + i};
            }
        out[n++] = (button_t){4, 4, SPEC_X - 8, SPEC_AXIS_H - 8, BUTTON_VIEW};
    }
    return n;
}

static bool is_current(int id)
{
    int band = band_of(s_state.channel), n = number_of(s_state.channel);
    if (id >= BUTTON_BAND && id < BUTTON_BAND + BAND_COUNT) return id - BUTTON_BAND == s_pick_band;
    return id >= BUTTON_CHANNEL && band >= 0 && n >= 0 && id == BUTTON_CHANNEL + band * 8 + n;
}

/* A button: a border with a fill inside, brighter while held, blue for the current channel. */
static void draw_button(canvas_t *c, int ox, const button_t *b)
{
    bool held = s_down && s_on_button && s_down_id == b->id, current = is_current(b->id);
    canvas_round_rect(c, b->x - ox, b->y, b->w, b->h, RADIUS, current ? CURRENT_EDGE : BUTTON_EDGE);
    canvas_round_rect(c, b->x - ox + EDGE, b->y + EDGE, b->w - 2 * EDGE, b->h - 2 * EDGE, RADIUS - EDGE,
                      held ? BUTTON_PRESSED : current ? BUTTON_CURRENT : BUTTON);
}

/* A channel button's history: bars along its foot, oldest on the left, each column the strongest reading of its
 * slice of time. One scale for every channel, so a transmitter stands out from the empty ones in grey. */
#define SPARK_FLOOR 20
#define SPARK_TOP 45

static int spark_h(const button_t *b)
{
    return b->h / 2;
}

static void draw_history_in(canvas_t *c, int ox, const button_t *b)
{
    const int8_t *h = s_ch_history[b->id - BUTTON_CHANNEL];
    int x0 = b->x - ox + 7, w = b->w - 14, sh = spark_h(b), y1 = b->y + b->h - 7;
    canvas_fill(c, x0, y1 - 1, w, 1, FAINT);
    for (int col = 0; col < w; ++col) {
        /* Column col covers samples from oldest to newest across the width. */
        int from = col * CH_HISTORY / w, to = (col + 1) * CH_HISTORY / w;
        int best = -128;
        for (int k = from; k < (to > from ? to : from + 1); ++k) {
            int v = h[(s_ch_head + k) % CH_HISTORY];
            if (v > best) best = v;
        }
        if (best == -128) continue;
        int bar = (best - SPARK_FLOOR) * (sh - 1) / (SPARK_TOP - SPARK_FLOOR);
        bar = bar < 1 ? 1 : bar > sh - 1 ? sh - 1 : bar;
        uint16_t color = best >= 35 ? GOOD : best >= 28 ? FAIR : DIM;
        canvas_fill(c, x0 + col, y1 - 1 - bar, 1, bar, color);
    }
}

static void format_uint(char *out, unsigned v);

/* A channel's number and frequency, centred in the part of its button above the history. */
static void number_in(canvas_t *c, int ox, const button_t *b, int ch, uint16_t color)
{
    const font_t *f = &font_large, *g = &font_small;
    char num[2] = {(char)('1' + ch % 8), '\0'}, mhz[6];
    format_uint(mhz, CHANNEL_MHZ[ch / 8][ch % 8]);
    int room = b->h - spark_h(b) - 7, block = f->ascent + 14 + g->ascent;
    int baseline = b->y + (room - block) / 2 + f->ascent;
    canvas_text(c, f, b->x - ox + (b->w - canvas_text_width(f, num)) / 2, baseline, num, color);
    canvas_text(c, g, b->x - ox + (b->w - canvas_text_width(g, mhz)) / 2, baseline + 14 + g->ascent, mhz, DIM);
}

static void text_in(canvas_t *c, int ox, const button_t *b, const font_t *f, const char *s, uint16_t color)
{
    int baseline = b->y + (b->h + f->ascent - f->descent) / 2 - 2;
    canvas_text(c, f, b->x - ox + (b->w - canvas_text_width(f, s)) / 2, baseline, s, color);
}

static void format_uint(char *out, unsigned v)
{
    char tmp[12];
    int n = 0;
    do tmp[n++] = (char)('0' + v % 10);
    while ((v /= 10) && n < 11);
    while (n) *out++ = tmp[--n];
    *out = '\0';
}

static void centred(canvas_t *c, const font_t *f, int y, const char *s, uint16_t color)
{
    canvas_text(c, f, (c->w - canvas_text_width(f, s)) / 2, y, s, color);
}

static void draw_status(canvas_t *c, int top)
{
    const ui_state_t *s = &s_state;
    char text[12];
    uint16_t mhz = s->mhz ? s->mhz : ui_channel_mhz(s->channel);
    if (s->decoding && mhz) {
        format_uint(text, mhz);
        int w = canvas_text_width(&font_small, text) + 5 + canvas_text_width(&font_small, "MHz");
        int x = canvas_text(c, &font_small, (c->w - w) / 2, top, text, DIM);
        canvas_text(c, &font_small, x + 5, top, "MHz", FAINT);
    }
    bool hdz = s->mode == UI_HDZERO;
    if (s->decoding) centred(c, &font_small, top + 32, hdz ? "HDZERO" : "ANALOG", hdz ? DIGITAL : DIM);
}

/* Indicators along the strip's foot: USB (faint when unplugged, green while streaming), then whichever of an open
 * console and switched-off touch apply. */
static void draw_icons(canvas_t *c, int y)
{
    const ui_state_t *s = &s_state;
    const icon_set_t *set = &icons_24;
    int x = 12, gap = set->w + 6;
    canvas_icon(c, set, ICON_USB, x, y, s->usb == UI_USB_STREAMING ? GOOD : s->usb == UI_USB_CONNECTED ? DIM : FAINT);
    x += gap;
    if (s->console) canvas_icon(c, set, ICON_DESKTOP, x, y, FAIR), x += gap;
    if (touch_locked()) {
        canvas_icon(c, set, ICON_HAND_POINTER, x, y, DIM);
        canvas_icon(c, set, ICON_SLASH, x, y, POOR);
    }
}

/* Bars of the last few seconds' signal, newest on the right, coloured by strength. */
static void draw_history(canvas_t *c, int x, int y, int w, int h)
{
    const char *label = s_state.mode == UI_HDZERO ? (s_state.locked ? "LINK" : "NO LINK") : (s_state.locked ? "SIGNAL" : "NO SIGNAL");
    canvas_text(c, &font_small, x, y - 8, label, s_state.locked ? DIM : POOR);
    canvas_fill(c, x, y + h - 1, w, 1, FAINT);
    int bars = w / (HISTORY_BAR_W + 1);
    bars = bars > HISTORY ? HISTORY : bars;
    for (int k = 0; k < bars; ++k) {
        int v = s_history[(s_history_head - 1 - k + HISTORY) % HISTORY];
        int bh = v * (h - 2) / 100, bx = x + w - (k + 1) * (HISTORY_BAR_W + 1);
        if (bh) canvas_fill(c, bx, y + h - 1 - bh, HISTORY_BAR_W, bh, v > 66 ? GOOD : v > 33 ? FAIR : POOR);
    }
}

#define HISTORY_Y 336
#define HISTORY_H 88

/* A channel's level for the spectrum: the strongest of the last second, and of the whole history for the peak. */
static int recent_level(int ch, int samples)
{
    int best = -128;
    for (int k = 1; k <= samples; ++k) {
        int v = s_ch_history[ch][(s_ch_head - k + CH_HISTORY) % CH_HISTORY];
        if (v > best) best = v;
    }
    return best;
}

/* The bump's height at dx from its centre, out of 256: (1 - t^2)^2, a bell that reaches 0 at the half width. */
static int bump(int dx, int half)
{
    if (dx < 0) dx = -dx;
    if (dx >= half) return 0;
    int t = dx * 256 / half, s = 256 - t * t / 256;
    return s * s / 256;
}

static int level_height(int level, int full)
{
    if (level == -128) return 0;
    int h = (level - SPARK_FLOOR) * full / (SPARK_TOP - SPARK_FLOOR);
    return h < 2 ? 2 : h > full ? full : h;
}

static uint16_t level_color(int level)
{
    return level >= 35 ? GOOD : level >= 28 ? FAIR : DIM;
}

/* Every channel as a bump at its real frequency, filled to its level, one band to a row as on a channel chart. */
static void draw_spectrum(canvas_t *c, const button_t *list, int n)
{
    int half = SPEC_HALF_MHZ * SPEC_W / (SPEC_MHZ1 - SPEC_MHZ0), tuned = band_of(s_state.channel);
    for (int mhz = 5650; mhz <= SPEC_MHZ1; mhz += 50) {
        int x = spec_x(mhz);
        char text[6];
        format_uint(text, (unsigned)mhz);
        canvas_fill(c, x, SPEC_AXIS_H - 4, 1, UI_H - SPEC_AXIS_H, FAINT);
        canvas_text(c, &font_small, x - canvas_text_width(&font_small, text) / 2, SPEC_AXIS_H - 8, text, DIM);
        format_uint(text, (unsigned)(mhz - SPEC_L_SHIFT));
        int ly = spec_row_y(BAND_COUNT - 1) + font_small.ascent + 2;
        if (x + 4 + canvas_text_width(&font_small, text) < UI_W)
            canvas_text(c, &font_small, x + 4, ly, text, FAINT);
    }
    for (int b = 0; b < BAND_COUNT; ++b) {
        int y = spec_row_y(b), base = y + SPEC_ROW_H - 2, full = SPEC_ROW_H - 10;
        canvas_fill(c, 8, base, UI_W - 16, 1, FAINT);
        canvas_text(c, &font_medium, 14, y + (SPEC_ROW_H + font_medium.ascent) / 2 - 2, BAND_NAMES[b], b == tuned ? FG : DIM);
        /* Outlines first, so a neighbour's fill can overlap them as the signals do. */
        for (int pass = 0; pass < 2; ++pass)
            for (int i = 0; i < 8; ++i) {
                const button_t *btn = &list[b * 8 + i];
                int ch = b * 8 + i, x = spec_x(spec_mhz(b, i));
                int now = recent_level(ch, 1000 / HISTORY_MS), peak = recent_level(ch, CH_HISTORY);
                int fill = level_height(now, full), top = level_height(peak, full);
                bool current = is_current(btn->id), held = s_down && s_on_button && s_down_id == btn->id;
                for (int dx = -half; dx <= half; ++dx) {
                    int k = bump(dx, half), px = x + dx, outline = full * k / 256, f = fill * k / 256, p = top * k / 256;
                    if (pass == 0) {
                        if (held || current) canvas_fill(c, px, base - outline, 1, outline, held ? BUTTON_PRESSED : BUTTON_CURRENT);
                        canvas_fill(c, px, base - outline - (current ? 2 : 1), 1, current ? 2 : 1, current ? CURRENT_EDGE : BUTTON_EDGE);
                    } else {
                        if (f) canvas_fill(c, px, base - f, 1, f, level_color(now));
                        if (p > f) canvas_fill(c, px, base - p, 1, 1, DIM);
                    }
                }
            }
        for (int i = 0; i < 8; ++i) {
            int x = spec_x(spec_mhz(b, i));
            bool current = is_current(list[b * 8 + i].id);
            char num[2] = {(char)('1' + i), '\0'};
            canvas_text(c, &font_small, x - canvas_text_width(&font_small, num) / 2, base - 6, num, current ? FG : DIM);
        }
    }
}

void ui_drawn_rows(int *y0, int *y1)
{
    *y0 = s_drawn_y0, *y1 = s_drawn_y1;
}

void ui_draw(canvas_t *c)
{
    if (!s_draw_all && s_draw_history) {
        canvas_fill(c, 0, HISTORY_Y, c->w, HISTORY_H, BG);
        draw_history(c, 12, HISTORY_Y, c->w - 24, HISTORY_H);
        s_drawn_y0 = HISTORY_Y, s_drawn_y1 = HISTORY_Y + HISTORY_H;
        return;
    }
    s_drawn_y0 = 0, s_drawn_y1 = c->h;
    button_t list[BAND_COUNT * 9];
    int n = buttons(list), ox = s_screen == SCREEN_PICKER ? 0 : s_strip_x;
    canvas_fill(c, 0, 0, c->w, c->h, BG);
    for (int i = 0; i < n && !touch_locked(); ++i)
        if (!(s_screen == SCREEN_PICKER && s_picker == PICKER_SPECTRUM && list[i].id >= BUTTON_CHANNEL)) draw_button(c, ox, &list[i]);
    int band = band_of(s_state.channel);
    if (s_screen == SCREEN_MAIN) {
        text_in(c, ox, &list[0], &font_large, s_state.decoding ? s_state.channel : "--", FG);
        draw_status(c, 172);
        draw_history(c, 12, HISTORY_Y, c->w - 24, HISTORY_H);
        draw_icons(c, UI_H - 12 - icons_24.h);
    } else if (s_picker == PICKER_ROWS) {
        for (int b = 0; b < BAND_COUNT; ++b)
            text_in(c, ox, &list[b], &font_medium, BAND_NAMES[b], b == s_pick_band ? FG : b == band ? CURRENT_EDGE : DIM);
        const button_t *v = &list[BAND_COUNT];
        canvas_icon(c, &icons_36, ICON_TOWER_BROADCAST, v->x + (v->w - icons_36.w) / 2, v->y + (v->h - icons_36.h) / 2, DIM);
        for (int i = BAND_COUNT + 1; i < n; ++i) {
            number_in(c, ox, &list[i], list[i].id - BUTTON_CHANNEL, is_current(list[i].id) ? FG : DIM);
            draw_history_in(c, ox, &list[i]);
        }
    } else {
        draw_spectrum(c, list, n);
        const button_t *v = &list[n - 1];
        canvas_icon(c, &icons_24, ICON_TABLE_CELLS, v->x + (v->w - icons_24.w) / 2, v->y + (v->h - icons_24.h) / 2, DIM);
    }
}

const char *ui_scan(void)
{
    static char band[2];
    int b = band_of(s_state.channel);
    (void)b;
    if (s_screen != SCREEN_PICKER) return NULL;
    if (s_picker == PICKER_SPECTRUM) return "all";
    band[0] = BANDS[s_pick_band];
    return band;
}

/* Each screen starts its channel history fresh rather than showing levels from an earlier visit. */
static void set_screen(screen_t screen)
{
    if (screen == s_screen) return;
    s_screen = screen;
    int b = band_of(s_state.channel);
    s_pick_band = b < 0 ? 0 : b;
    for (int i = 0; i < 48; ++i)
        for (int k = 0; k < CH_HISTORY; ++k) s_ch_history[i][k] = -128;
}

void ui_open(int screen)
{
    set_screen(screen ? SCREEN_PICKER : SCREEN_MAIN);
    if (screen) s_picker = screen == 2 ? PICKER_SPECTRUM : PICKER_ROWS;
    s_dirty = true;
}

static int hit(int x, int y)
{
    button_t list[BAND_COUNT * 9];
    int n = buttons(list);
    for (int i = 0; i < n; ++i)
        if (x >= list[i].x && x < list[i].x + list[i].w && y >= list[i].y && y < list[i].y + list[i].h) return list[i].id;
    return BUTTON_NONE;
}

static bool tune(int id, ui_action_t *out)
{
    int b = (id - BUTTON_CHANNEL) / 8, n = (id - BUTTON_CHANNEL) % 8;
    out->kind = UI_TUNE;
    out->channel[0] = BANDS[b];
    out->channel[1] = (char)('1' + n);
    out->channel[2] = '\0';
    return true;
}

/* A press acts when lifted on the button it went down on. A tap on no button closes the picker. */
bool ui_touch(int x, int y, bool down, ui_action_t *out)
{
    out->kind = UI_NOTHING;
    if (touch_locked()) {
        s_down = s_on_button = false;
        set_screen(SCREEN_MAIN);
        return false;
    }
    int id = hit(x, y);
    if (down) {
        if (!s_down) s_down = true, s_down_id = id;
        bool on = id == s_down_id && id != BUTTON_NONE;
        if (on != s_on_button) s_dirty = true;
        s_on_button = on;
        return false;
    }
    if (!s_down) return false;
    bool tapped = id == s_down_id;
    int pressed = s_down_id;
    s_down = s_on_button = false;
    s_down_id = BUTTON_NONE;
    s_dirty = true;
    if (!tapped) return false;
    if (pressed == BUTTON_TUNE && s_state.decoding) {
        set_screen(SCREEN_PICKER);
    } else if (pressed == BUTTON_VIEW) {
        s_picker = s_picker == PICKER_ROWS ? PICKER_SPECTRUM : PICKER_ROWS;
    } else if (pressed >= BUTTON_BAND && pressed < BUTTON_BAND + BAND_COUNT) {
        s_pick_band = pressed - BUTTON_BAND;
        for (int i = 0; i < 48; ++i)
            for (int k = 0; k < CH_HISTORY; ++k) s_ch_history[i][k] = -128;
    } else if (pressed >= BUTTON_CHANNEL) {
        set_screen(SCREEN_MAIN);
        return tune(pressed, out);
    } else if (pressed == BUTTON_NONE && s_screen != SCREEN_MAIN) {
        set_screen(SCREEN_MAIN);
    }
    return false;
}
