/* NEON (ARMv7) implementation of ca_sharpen. Compiled with -mfpu=neon;
 * only called after a runtime HWCAP_NEON check from comicassist.c.
 * All arithmetic is fixed-point integer — no floating point in the hot path.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <arm_neon.h>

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
