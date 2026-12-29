/* Shared helpers for comicassistant native image enhancement. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef HAVE_NEON
#include <sys/auxv.h>
#ifndef HWCAP_NEON
#define HWCAP_NEON (1 << 12)
#endif
extern void ca_sharpen_neon(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength);
static int has_neon(void)
{
    static int cached = -1;
    if (cached < 0) cached = (getauxval(AT_HWCAP) & HWCAP_NEON) ? 1 : 0;
    return cached;
}
#endif

/* 3x3 cross unsharp in place.
 * out = c + ((4c - l - r - u - d) * strength + 128) >> 8, clamped 0..255.
 * Border rows/cols are left untouched (same semantics as the Lua fallback).
 * strength in 0..500.
 */
void ca_sharpen(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength)
{
    if (!data || w < 3 || h < 3 || strength <= 0) return;
#ifdef HAVE_NEON
    if (has_neon()) {
        ca_sharpen_neon(data, stride, x0, y0, w, h, strength);
        return;
    }
#endif
    if (strength > 500) strength = 500;
    uint8_t *prev = (uint8_t *)malloc((size_t)w);
    uint8_t *cur  = (uint8_t *)malloc((size_t)w);
    if (!prev || !cur) { free(prev); free(cur); return; }
    const int y_end = y0 + h;
    memcpy(prev, data + (size_t)stride * y0 + x0, (size_t)w);
    memcpy(cur, data + (size_t)stride * (y0 + 1) + x0, (size_t)w);
    for (int y = y0 + 1; y < y_end - 1; y++) {
        uint8_t *out = data + (size_t)stride * y + x0;
        const uint8_t *dn = out + stride; /* still original: written only on next row */
        for (int c = 1; c < w - 1; c++) {
            int cc = cur[c];
            int d = 4 * cc - cur[c - 1] - cur[c + 1] - prev[c] - dn[c];
            int v = cc + ((d * strength + 128) >> 8);
            if (v < 0) v = 0; else if (v > 255) v = 255;
            out[c] = (uint8_t)v;
        }
        if (y + 1 < y_end - 1) {
            memcpy(prev, cur, (size_t)w);
            memcpy(cur, dn, (size_t)w);
        }
    }
    free(prev);
    free(cur);
}

/* Build the auto-gray LUT from a 2x2-strided histogram (KCC autolevel + 8% dark percentile).
 * Returns 1 if LUT is usable, 0 if page is low-contrast or has no valid black point.
 * Pure integer arithmetic; no floating point anywhere in the hot path.
 */
int ca_build_gray_lut(uint8_t *data, int stride, int x0, int y0, int w, int h,
                      int strength, int inverse, uint8_t *lut)
{
    uint32_t hist[256];
    memset(hist, 0, sizeof(hist));
    for (int y = y0; y < y0 + h; y += 2) {
        const uint8_t *row = data + (size_t)stride * y + x0;
        for (int c = 0; c < w; c += 2) {
            int v = row[c];
            if (inverse) v = 255 - v;
            hist[v]++;
        }
    }
    int lo = 0, hi = 255;
    while (lo < 255 && hist[lo] == 0) lo++;
    while (hi > 0 && hist[hi] == 0) hi--;
    if (hi - lo < 255 - 32 * 3) return 0;
    int bp = 0, best = -1;
    for (int i = 0; i < 64; i++) {
        if ((int)hist[i] > best) { best = (int)hist[i]; bp = i; }
    }
    uint32_t total = 0;
    for (int i = 0; i < 256; i++) total += hist[i];
    uint32_t target = total * 8 / 100;
    uint32_t cum = 0;
    int bp_tail = 255;
    for (int i = 0; i < 256; i++) {
        cum += hist[i];
        if (cum >= target) { bp_tail = i; break; }
    }
    if (bp_tail > bp) bp = bp_tail;
    if (hi <= bp) return 0;
    const int denom = hi - bp;
    /* t = round((d-bp)*255/denom), v = round(d + (t-d)*s) */
    for (int r = 0; r < 256; r++) {
        int d = inverse ? (255 - r) : r;
        int t;
        if (d <= bp) {
            t = 0;
        } else {
            t = ((d - bp) * 255 + denom / 2) / denom;
            if (t > 255) t = 255;
        }
        int num = (t - d) * strength;
        int v = d + (num >= 0 ? (num + 50) / 100 : (num - 50) / 100);
        if (v < 0) v = 0; else if (v > 255) v = 255;
        lut[r] = (uint8_t)(inverse ? (255 - v) : v);
    }
    return 1;
}

/* Auto gray in place. Returns 1 if processed, 0 if skipped. */
int ca_auto_gray(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength, int inverse)
{
    if (!data || w <= 0 || h <= 0 || strength <= 0) return 0;
    if (strength > 100) strength = 100;
    uint8_t lut[256];
    if (!ca_build_gray_lut(data, stride, x0, y0, w, h, strength, inverse, lut)) return 0;
    for (int y = y0; y < y0 + h; y++) {
        uint8_t *row = data + (size_t)stride * y + x0;
        for (int c = 0; c < w; c++) row[c] = lut[row[c]];
    }
    return 1;
}

/* Auto-gray + sharpen: two passes with NEON LUT + NEON unsharp. */
void ca_enhance(uint8_t *data, int stride, int x0, int y0, int w, int h,
                int ag_strength, int inverse, int sh_strength)
{
    if (ag_strength > 0) ca_auto_gray(data, stride, x0, y0, w, h, ag_strength, inverse);
    if (sh_strength > 0) ca_sharpen(data, stride, x0, y0, w, h, sh_strength);
}
