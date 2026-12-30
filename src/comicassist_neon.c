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
