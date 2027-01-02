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
extern void ca_denoise_neon(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength, int passes);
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

/* Edge-preserving sigma filter (3x3), in place.
 * For each interior pixel c: average c and its 8 neighbours, but only count a
 * neighbour n when |n - c| <= CA_DENOISE_T. Then blend by strength/100:
 *     out = c + round((avg - c) * strength / 100),  avg = round(sum / cnt)
 * Flat areas (noise/grain/blocking) smooth fully; line art and screentones are
 * excluded across edges because their step exceeds the threshold; symmetric
 * linear ramps average back to the centre, so gradients survive intact.
 * Border rows/cols are left untouched (same semantics as the Lua fallback).
 * strength in 0..200:
 *   0..100   blend = strength%, gate T = 24
 *   100..200 blend stays 100% and the gate widens from 24 to 48
 *            (T = 24 + (strength-100)*24/100)
 * Blending past 100% is deliberately not linear: avg is already fully applied at
 * 100%, so a 200% linear blend would overshoot the mean and merely invert the
 * residual noise. Widening T instead lets faint compression halo around text
 * (25..48 gray levels off the paper) join the average.
 * passes 1 (normal) or 2 (stronger: clears the residual halo of pixels 2px from
 * a line, at the cost of a second scan).
 */
#define CA_DENOISE_T 24
#define CA_DENOISE_T_MAX 48

/* Blend factor (%) and neighbour gate T for a 0..200 strength. */
static int ca_denoise_blend(int strength)
{
    return strength > 100 ? 100 : strength;
}
static int ca_denoise_gate(int strength)
{
    if (strength <= 100) return CA_DENOISE_T;
    if (strength > 200) strength = 200;
    return CA_DENOISE_T + ((strength - 100) * (CA_DENOISE_T_MAX - CA_DENOISE_T)) / 100;
}
/* avg = (sum + cnt/2) / cnt without a runtime integer division (ARMv7-A has no
 * hardware udiv; gcc emits an __aeabi_uidiv libcall per pixel, ~3x slower in
 * practice). ceil(65536/cnt) reciprocal, verified exact for cnt 1..9 and
 * sum 0..2295 (9*255).
 */
static const uint32_t ca_avg_recip[10] = {
    0, 65536, 32768, 21846, 16384, 13108, 10923, 9363, 8192, 7282
};

/* One output row from three input rows (prev/cur/next) — scalar reference.
 * Writes out[0..w-1]; columns 0 and w-1 copy cur's value (untouched border). */
static void ca_denoise_row_scalar(const uint8_t *prev, const uint8_t *cur,
                                  const uint8_t *next, uint8_t *out,
                                  int w, int strength)
{
    const int T = ca_denoise_gate(strength);
    const int blend = ca_denoise_blend(strength);
    out[0] = cur[0];
    out[w - 1] = cur[w - 1];
    for (int c = 1; c < w - 1; c++) {
        const int cc = cur[c];
        int sum = cc, cnt = 1;
        int v;
#define CA_ACC(v) do { int t_ = (v); int d_ = t_ - cc; if (d_ <= T && -d_ <= T) { sum += t_; cnt++; } } while (0)
        CA_ACC(prev[c - 1]); CA_ACC(prev[c]); CA_ACC(prev[c + 1]);
        CA_ACC(cur[c - 1]);                   CA_ACC(cur[c + 1]);
        CA_ACC(next[c - 1]); CA_ACC(next[c]); CA_ACC(next[c + 1]);
#undef CA_ACC
        v = (int)((((uint32_t)sum + (uint32_t)(cnt / 2)) * ca_avg_recip[cnt]) >> 16);
        int d = (v - cc) * blend;
        /* branchless round-half-away-from-zero: (d>>31)|1 is -1 or +1 */
        int res = cc + (d + ((d >> 31) | 1) * 50) / 100;
        if (res < 0) res = 0; else if (res > 255) res = 255;
        out[c] = (uint8_t)res;
    }
}

typedef void (*ca_row_fn)(const uint8_t *prev, const uint8_t *cur, const uint8_t *next,
                          uint8_t *out, int w, int strength);

/* Shared streaming driver for the scalar and NEON row kernels.
 * passes == 1: classic sliding window over the image rows, writing back in
 *   place (rows are only overwritten after their neighbours were copied).
 * passes == 2: two-stage pipeline in O(w) memory. Pass-1 rows are produced one
 *   row ahead into a 3-row ring (A), and pass 2 consumes A[y-1], A[y], A[y+1]
 *   to overwrite data row y. Pass-1 reads original data rows y..y+2, which are
 *   still untouched at that point, so no full-image copy is needed.
 * Border rows and columns stay untouched, exactly like two sequential calls
 * of the single-pass filter.
 */
void ca_denoise_stream(uint8_t *data, int stride, int x0, int y0, int w, int h,
                       int strength, int passes, ca_row_fn rowfn)
{
    if (!data || w < 3 || h < 3 || strength <= 0) return;
    if (passes < 1) passes = 1;
    if (passes > 2) passes = 2;
    uint8_t *ring = (uint8_t *)malloc((size_t)w * 3);
    if (!ring) return;
    uint8_t *r0 = ring, *r1 = ring + w, *r2 = ring + 2 * w;
    const int y_end = y0 + h;
#define CA_ROW(y) (data + (size_t)stride * (y) + x0)

    if (passes == 1) {
        memcpy(r0, CA_ROW(y0), (size_t)w);
        memcpy(r1, CA_ROW(y0 + 1), (size_t)w);
        uint8_t *prev = r0, *cur = r1, *next = r2, *tmp;
        for (int y = y0 + 1; y < y_end - 1; y++) {
            uint8_t *out = CA_ROW(y);
            memcpy(next, out + stride, (size_t)w);
            rowfn(prev, cur, next, out, w, strength);
            tmp = prev; prev = cur; cur = next; next = tmp;
        }
    } else {
        /* A ring: P1(y-1), P1(y), P1(y+1) */
        uint8_t *ap = r0, *ac = r1, *an = r2, *tmp;
        memcpy(ap, CA_ROW(y0), (size_t)w);                       /* P1(y0) = original border row */
        rowfn(CA_ROW(y0), CA_ROW(y0 + 1), CA_ROW(y0 + 2), ac, w, strength); /* P1(y0+1) */
        for (int y = y0 + 1; y < y_end - 1; y++) {
            if (y + 1 == y_end - 1) {
                memcpy(an, CA_ROW(y_end - 1), (size_t)w);        /* P1(last) = original border row */
            } else {
                rowfn(CA_ROW(y), CA_ROW(y + 1), CA_ROW(y + 2), an, w, strength);
            }
            rowfn(ap, ac, an, CA_ROW(y), w, strength);
            tmp = ap; ap = ac; ac = an; an = tmp;
        }
    }
#undef CA_ROW
    free(ring);
}

void ca_denoise(uint8_t *data, int stride, int x0, int y0, int w, int h,
                int strength, int passes)
{
    if (!data || w < 3 || h < 3 || strength <= 0) return;
    if (strength > 200) strength = 200;
#ifdef HAVE_NEON
    if (has_neon()) {
        ca_denoise_neon(data, stride, x0, y0, w, h, strength, passes);
        return;
    }
#endif
    ca_denoise_stream(data, stride, x0, y0, w, h, strength, passes, ca_denoise_row_scalar);
}

/* Auto-gray + sharpen: two passes with NEON LUT + NEON unsharp. */
void ca_enhance(uint8_t *data, int stride, int x0, int y0, int w, int h,
                int ag_strength, int inverse, int sh_strength)
{
    if (ag_strength > 0) ca_auto_gray(data, stride, x0, y0, w, h, ag_strength, inverse);
    if (sh_strength > 0) ca_sharpen(data, stride, x0, y0, w, h, sh_strength);
}
