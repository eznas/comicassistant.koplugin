/* NEON (ARMv7) implementation of ca_sharpen. Compiled with -mfpu=neon;
 * only called after a runtime HWCAP_NEON check from comicassist.c.
 * All arithmetic is fixed-point integer — no floating point in the hot path.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <arm_neon.h>

static inline int sum16_u16(uint16x8_t v)
{
    uint32x4_t s32 = vpaddlq_u16(v);
    uint64x2_t s64 = vpaddlq_u32(s32);
    return (int)(vgetq_lane_u64(s64, 0) + vgetq_lane_u64(s64, 1));
}

/* Batch row-ink: 22 samples (cols 5..26 of 32), count dark (<235). Replaces per-pixel Lua FFI loop. */
void ca_row_ink_neon(const uint8_t *data, int stride, int bw, int bh,
                     int ex, int ey, int x0, int w, int y_start, int y_end,
                     int bpp, float *ink)
{
    if (!data || !ink || bw <= 0 || bh <= 0 || y_end <= y_start) return;
    int offsets[22];
    for (int c = 0; c < 22; c++) {
        int col = x0 + ((5 + c) * w + 16) / 32; /* matches floor(x + c*w/32 + 0.5) */
        offsets[c] = (col - ex) * bpp;
    }
    const uint8x16_t vthr = vdupq_n_u8(235);
    const uint8x16_t vone = vdupq_n_u8(1);
    for (int y = y_start; y < y_end; y++) {
        int br = y - ey;
        if (br < 0 || br >= bh) { ink[y - y_start] = 1.0f; continue; }
        const uint8_t *row = data + (size_t)stride * br;
        uint8_t buf[32];
        int valid = 0;
        for (int c = 0; c < 22; c++) {
            int off = offsets[c];
            if (off >= 0 && off < bw * bpp) {
                buf[c] = (bpp == 1) ? row[off]
                       : (uint8_t)(((int)row[off] + row[off + 1] + row[off + 2]) / 3);
                valid++;
            } else {
                buf[c] = 255;
            }
        }
        for (int k = 22; k < 32; k++) buf[k] = 255;
        if (valid == 0) { ink[y - y_start] = 1.0f; continue; }
        uint8x16_t m0 = vandq_u8(vcltq_u8(vld1q_u8(buf), vthr), vone);
        uint8x16_t m1 = vandq_u8(vcltq_u8(vld1q_u8(buf + 16), vthr), vone);
        uint16x8_t s16 = vaddq_u16(vaddl_u8(vget_low_u8(m0), vget_high_u8(m0)),
                                   vaddl_u8(vget_low_u8(m1), vget_high_u8(m1)));
        int dark = sum16_u16(s16);
        ink[y - y_start] = (float)dark / 22.0f;
    }
}

/* Unsharp kernel:
 * out[c] = cur[c] + ((4*cur[c] - cur[c-1] - cur[c+1] - prev[c] - dn[c]) * strength + 128) >> 8
 * <=200%: Q15 fast path (VQRDMULH(diff, strength*128) == diff*strength/256).
 * >200%:  int32 path (diff*strength would overflow int16).
 */
void ca_sharpen_neon(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength)
{
    if (!data || w < 3 || h < 3 || strength <= 0) return;
    if (strength > 500) strength = 500;
    uint8_t *b0 = (uint8_t *)malloc((size_t)w * 3);
    if (!b0) return;
    uint8_t *prev = b0, *cur = b0 + w, *dn = b0 + 2 * w;
    const int y_end = y0 + h;
    memcpy(prev, data + (size_t)stride * y0 + x0, (size_t)w);
    memcpy(cur, data + (size_t)stride * (y0 + 1) + x0, (size_t)w);
    const int16x8_t vk16 = vdupq_n_s16((int16_t)(strength * 128));
    const int32x4_t vk32 = vdupq_n_s32(strength);
    const int32x4_t v128 = vdupq_n_s32(128);
    for (int y = y0 + 1; y < y_end - 1; y++) {
        uint8_t *out = data + (size_t)stride * y + x0;
        const uint8_t *orig_dn = out + stride;
        memcpy(dn, orig_dn, (size_t)w);
        int c = 1;
        for (; c + 8 <= w - 1; c += 8) {
            int16x8_t cc = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(cur + c)));
            int16x8_t l  = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(cur + c - 1)));
            int16x8_t r  = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(cur + c + 1)));
            int16x8_t u  = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(prev + c)));
            int16x8_t d  = vreinterpretq_s16_u16(vmovl_u8(vld1_u8(dn + c)));
            int16x8_t sum = vaddq_s16(vaddq_s16(l, r), vaddq_s16(u, d));
            int16x8_t diff = vsubq_s16(vshlq_n_s16(cc, 2), sum);
            int16x8_t v;
            if (strength <= 200) {
                v = vaddq_s16(cc, vqrdmulhq_s16(diff, vk16));
            } else {
                int32x4_t dlo = vmovl_s16(vget_low_s16(diff));
                int32x4_t dhi = vmovl_s16(vget_high_s16(diff));
                int32x4_t clo = vmovl_s16(vget_low_s16(cc));
                int32x4_t chi = vmovl_s16(vget_high_s16(cc));
                int32x4_t rlo = vaddq_s32(clo, vshrq_n_s32(vaddq_s32(vmulq_s32(dlo, vk32), v128), 8));
                int32x4_t rhi = vaddq_s32(chi, vshrq_n_s32(vaddq_s32(vmulq_s32(dhi, vk32), v128), 8));
                v = vcombine_s16(vqmovn_s32(rlo), vqmovn_s32(rhi));
            }
            vst1_u8(out + c, vqmovun_s16(v));
        }
        for (; c < w - 1; c++) {
            int cc = cur[c];
            int d = 4 * cc - cur[c - 1] - cur[c + 1] - prev[c] - dn[c];
            int v = cc + ((d * strength + 128) >> 8);
            if (v < 0) v = 0; else if (v > 255) v = 255;
            out[c] = (uint8_t)v;
        }
        out[0] = cur[0];
        out[w - 1] = cur[w - 1];
        uint8_t *tmp = prev; prev = cur; cur = dn; dn = tmp;
    }
    free(b0);
}

/* ---- ca_denoise_neon: 16 px/iter edge-preserving sigma filter (3x3) ----
 * The 8-neighbour gather (abs-diff, compare, masked accumulate, count) is the
 * expensive part and runs 16 pixels at a time on NEON. The tiny per-pixel
 * finalise step (avg = (sum + cnt/2)/cnt, blend by strength/100) stays scalar
 * on the stacked sums/counts so the result is bit-identical to ca_denoise.
 * ARMv7 NEON has no vector integer divide, hence the split; the scalar tail
 * uses the same reciprocal table as comicassist.c.
 * Only one row is processed here; row buffering (single pass and the two-pass
 * ring pipeline) lives in ca_denoise_stream() in comicassist.c.
 */
static const uint32_t ca_dn_avg_recip[10] = {
    0, 65536, 32768, 21846, 16384, 13108, 10923, 9363, 8192, 7282
};

/* Same mapping as comicassist.c: 0..100 -> blend%, 100..200 -> blend 100%
 * with the neighbour gate widening 24..48. */
static int ca_dn_blend(int strength) { return strength > 100 ? 100 : strength; }
static int ca_dn_gate(int strength)
{
    if (strength <= 100) return 24;
    if (strength > 200) strength = 200;
    return 24 + ((strength - 100) * 24) / 100;
}

static void ca_denoise_row_neon(const uint8_t *prev, const uint8_t *cur,
                                const uint8_t *next, uint8_t *out,
                                int w, int strength)
{
    const int T = ca_dn_gate(strength);
    const int blend = ca_dn_blend(strength);
    const uint8x16_t vt = vdupq_n_u8((uint8_t)T);
    uint16_t sumbuf[16] __attribute__((aligned(16)));
    uint8_t cntbuf[16] __attribute__((aligned(16)));
    out[0] = cur[0];
    out[w - 1] = cur[w - 1];
    int c = 1;
    for (; c + 16 <= w - 1; c += 16) {
        const uint8x16_t cc = vld1q_u8(cur + c);
        uint16x8_t sumLo = vmovl_u8(vget_low_u8(cc));
        uint16x8_t sumHi = vmovl_u8(vget_high_u8(cc));
        uint8x16_t cnt8 = vdupq_n_u8(1);
#define CA_ACC(ptr) do { \
            uint8x16_t n_ = vld1q_u8(ptr); \
            uint8x16_t m_ = vcleq_u8(vabdq_u8(n_, cc), vt); \
            uint8x16_t k_ = vandq_u8(n_, m_); \
            sumLo = vaddw_u8(sumLo, vget_low_u8(k_)); \
            sumHi = vaddw_u8(sumHi, vget_high_u8(k_)); \
            cnt8 = vsubq_u8(cnt8, m_); \
        } while (0)
        CA_ACC(prev + c - 1); CA_ACC(prev + c); CA_ACC(prev + c + 1);
        CA_ACC(cur + c - 1);                     CA_ACC(cur + c + 1);
        CA_ACC(next + c - 1); CA_ACC(next + c); CA_ACC(next + c + 1);
#undef CA_ACC
        vst1q_u16(sumbuf, sumLo);
        vst1q_u16(sumbuf + 8, sumHi);
        vst1q_u8(cntbuf, cnt8);
        for (int k = 0; k < 16; k++) {
            const int cc0 = cur[c + k];
            const int cnt = cntbuf[k];
            const int sum = sumbuf[k];
            const int avg = (int)((((uint32_t)sum + (uint32_t)(cnt / 2)) * ca_dn_avg_recip[cnt]) >> 16);
            const int d = (avg - cc0) * blend;
            const int res = cc0 + (d + ((d >> 31) | 1) * 50) / 100;
            out[c + k] = (uint8_t)(res < 0 ? 0 : (res > 255 ? 255 : res));
        }
    }
    for (; c < w - 1; c++) {
        const int cc = cur[c];
        int sum = cc, cnt = 1;
        int v;
#define CA_ACC1(vv) do { int t_ = (vv); int d_ = t_ - cc; if (d_ <= T && -d_ <= T) { sum += t_; cnt++; } } while (0)
        CA_ACC1(prev[c - 1]); CA_ACC1(prev[c]); CA_ACC1(prev[c + 1]);
        CA_ACC1(cur[c - 1]);                    CA_ACC1(cur[c + 1]);
        CA_ACC1(next[c - 1]); CA_ACC1(next[c]); CA_ACC1(next[c + 1]);
#undef CA_ACC1
        v = (int)((((uint32_t)sum + (uint32_t)(cnt / 2)) * ca_dn_avg_recip[cnt]) >> 16);
        int d = (v - cc) * blend;
        int res = cc + (d + ((d >> 31) | 1) * 50) / 100;
        if (res < 0) res = 0; else if (res > 255) res = 255;
        out[c] = (uint8_t)res;
    }
}

typedef void (*ca_row_fn)(const uint8_t *prev, const uint8_t *cur, const uint8_t *next,
                          uint8_t *out, int w, int strength);
extern void ca_denoise_stream(uint8_t *data, int stride, int x0, int y0, int w, int h,
                              int strength, int passes, ca_row_fn rowfn);

void ca_denoise_neon(uint8_t *data, int stride, int x0, int y0, int w, int h,
                     int strength, int passes)
{
    if (!data || w < 3 || h < 3 || strength <= 0) return;
    if (strength > 200) strength = 200;
    ca_denoise_stream(data, stride, x0, y0, w, h, strength, passes, ca_denoise_row_neon);
}
