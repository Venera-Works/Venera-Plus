// 模型与授权见同目录 LICENSE。只使用调用方提供的内存，不保留跨帧指针。
#include <stdint.h>
#include "weights.h"

#if defined(_WIN32)
#define SR_EXPORT __declspec(dllexport)
#else
#define SR_EXPORT __attribute__((visibility("default"), used))
#endif

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
typedef float32x4_t Vec;
#define LOAD(p) vld1q_f32(p)
#define STORE(p, v) vst1q_f32(p, v)
#define SPLAT(v) vdupq_n_f32(v)
#define ADD(a, b) vaddq_f32(a, b)
#define MAC(a, p, v) vmlaq_n_f32(a, LOAD(p), v)
#define POS(a) vmaxq_f32(a, SPLAT(0.0f))
#define NEG(a) vminq_f32(a, SPLAT(0.0f))
#define MUL(a, b) vmulq_f32(a, b)
#elif defined(__SSE2__) || defined(_M_X64)
#include <emmintrin.h>
typedef __m128 Vec;
#define LOAD(p) _mm_loadu_ps(p)
#define STORE(p, v) _mm_storeu_ps(p, v)
#define SPLAT(v) _mm_set1_ps(v)
#define ADD(a, b) _mm_add_ps(a, b)
#define MAC(a, p, v) ADD(a, _mm_mul_ps(LOAD(p), SPLAT(v)))
#define POS(a) _mm_max_ps(a, SPLAT(0.0f))
#define NEG(a) _mm_min_ps(a, SPLAT(0.0f))
#define MUL(a, b) _mm_mul_ps(a, b)
#endif

typedef struct {
    const float *weights;
    int depth, inputs, features, outputs;
} Model;

// 与 Dart 侧的权重编号对应。features 包含 Anime4K 分离出的正负通道。
static const Model models[] = {
    {anime4k_s, 4, 3, 8, 4},
    {anime4k_s_denoise, 4, 3, 8, 4},
    {anime4k_l, 4, 3, 16, 12},
    {anime4k_l_denoise, 4, 3, 16, 12},
    {acnet4_box, 6, 1, 8, 4},
    {acnet4, 6, 1, 8, 4},
    {acnet4_hdn, 6, 1, 8, 4},
    {acnet8_box, 10, 1, 8, 4},
    {acnet8, 10, 1, 8, 4},
    {acnet8_hdn, 10, 1, 8, 4},
};

enum { tile = 128 };

SR_EXPORT int32_t venera_sr_workspace(int32_t id) {
    if ((unsigned)id >= sizeof(models) / sizeof(models[0])) return 0;
    const Model *m = models + id;
    return 3 * (tile + 2 * m->depth) * (m->inputs + (m->depth - 1) * m->features);
}

static int edge(int x, int size) { return x < 0 ? 0 : x >= size ? size - 1 : x; }

static float luma(float r, float g, float b) { return 0.299f * r + 0.587f * g + 0.114f * b; }

static uint8_t quantize(float v) { return v <= 0 ? 0 : v >= 255 ? 255 : (uint8_t)(v + 0.5f); }

// 输出通道连续，三行独立累加。ARM 和 x86 每次同时计算四个输出。
static void conv(const float *a, const float *b, const float *c, const float *kernel, int inputs,
                 int outputs, float *result) {
    const int n = 3 * inputs;
    const int row = n * outputs;
    const float *bias = kernel + 3 * row;
#ifdef LOAD
    // ACNet 和 CNN L 的隐藏层有八个输出，复用每个广播值和连续的两组权重。
    if (outputs == 8) {
        Vec lo0 = LOAD(bias), lo1 = SPLAT(0.0f), lo2 = SPLAT(0.0f);
        Vec hi0 = LOAD(bias + 4), hi1 = SPLAT(0.0f), hi2 = SPLAT(0.0f);
        for (int i = 0; i < n; ++i, kernel += 8) {
            lo0 = MAC(lo0, kernel, a[i]);
            hi0 = MAC(hi0, kernel + 4, a[i]);
            lo1 = MAC(lo1, kernel + row, b[i]);
            hi1 = MAC(hi1, kernel + row + 4, b[i]);
            lo2 = MAC(lo2, kernel + 2 * row, c[i]);
            hi2 = MAC(hi2, kernel + 2 * row + 4, c[i]);
        }
        STORE(result, ADD(ADD(lo0, lo1), lo2));
        STORE(result + 4, ADD(ADD(hi0, hi1), hi2));
        return;
    }
    for (int o = 0; o < outputs; o += 4) {
        Vec s0 = LOAD(bias + o), s1 = SPLAT(0.0f), s2 = SPLAT(0.0f);
        const float *k = kernel + o;
        for (int i = 0; i < n; ++i, k += outputs) {
            s0 = MAC(s0, k, a[i]);
            s1 = MAC(s1, k + row, b[i]);
            s2 = MAC(s2, k + 2 * row, c[i]);
        }
        STORE(result + o, ADD(ADD(s0, s1), s2));
    }
#else
    for (int o = 0; o < outputs; ++o) {
        float s = bias[o];
        const float *k = kernel + o;
        for (int i = 0; i < n; ++i, k += outputs) {
            s += a[i] * k[0] + b[i] * k[row] + c[i] * k[2 * row];
        }
        result[o] = s;
    }
#endif
}

// 在像素中心做双线性采样。透明边界按预乘色插值，禁止卷积修改 alpha。
static void reconstruct(const Model *m, const float *residual, int x, int y, const uint8_t *src,
                        uint8_t *dst, int w, int h, int ch) {
    const int colors = ch <= 2 ? 1 : 3;
    const uint8_t *p = src + (y * w + x) * ch;
    const float center = colors == 1 ? p[0] : luma(p[0], p[1], p[2]);
    for (int i = 0; i < 4; ++i) {
        const int dx = i & 1, dy = i >> 1;
        const int ox = (edge(x + 2 * dx - 1, w) - x) * ch;
        const int oy = (edge(y + 2 * dy - 1, h) - y) * w * ch;
        const uint8_t *u = p + ox, *v = p + oy, *q = p + ox + oy;
        uint8_t *out = dst + ((2 * y + dy) * (2 * w) + 2 * x + dx) * ch;
        if (ch != colors) {
            const int alpha = 9 * p[colors] + 3 * (u[colors] + v[colors]) + q[colors];
            out[colors] = (uint8_t)((alpha + 8) / 16);
            // 均匀的半透明正文仍按原色推理，仅跨透明边界时改用预乘色。
            if (!alpha || p[colors] != u[colors] || p[colors] != v[colors] ||
                p[colors] != q[colors]) {
                for (int j = 0; j < colors; ++j) {
                    const int sum = 9 * p[j] * p[colors] + 3 * u[j] * u[colors] +
                                    3 * v[j] * v[colors] + q[j] * q[colors];
                    out[j] = alpha ? (uint8_t)((sum + alpha / 2) / alpha) : 0;
                }
                continue;
            }
        }
        float rgb[3];
        for (int j = 0; j < colors; ++j) {
            rgb[j] = (9 * p[j] + 3 * (u[j] + v[j]) + q[j]) * (1.0f / 16.0f);
        }
        if (m->inputs == 1) {
            // ACNet 的残差相对原始亮度，色度沿用插值结果。
            float value = center + 255.0f * residual[i];
            value = value < 0 ? 0 : value > 255 ? 255 : value;
            const float delta = value - (colors == 1 ? rgb[0] : luma(rgb[0], rgb[1], rgb[2]));
            for (int j = 0; j < colors; ++j)
                out[j] = quantize(rgb[j] + delta);
        } else if (m->outputs == 12 && colors == 1) {
            out[0] =
                quantize(rgb[0] + 255.0f * luma(residual[i], residual[4 + i], residual[8 + i]));
        } else {
            for (int j = 0; j < colors; ++j) {
                out[j] = quantize(rgb[j] + 255.0f * residual[i + (m->outputs == 12 ? 4 * j : 0)]);
            }
        }
    }
}

// 每次只推进一行短条，调用之间可响应 isolate 取消。每层仅保留三个输入行。
// 每边多读 depth 列，每次卷积收窄一列。图像边界在每一层单独复制。
SR_EXPORT int32_t venera_sr_step(const uint8_t *src, uint8_t *dst, float *work, int32_t id,
                                 int32_t w, int32_t h, int32_t ch, int32_t position) {
    const Model *m = models + id;
    const int acnet = m->inputs == 1;
    const int steps = h + m->depth;
    const int left = position / steps * tile;
    const int step = position % steps;
    const int span = w - left < tile ? w - left : tile;
    const int pitch = span + 2 * m->depth;
    const int origin = left - m->depth;
    if (step < h) {
        float *row = work + (step % 3) * pitch * m->inputs;
        for (int i = 0; i < pitch; ++i) {
            const uint8_t *p = src + (step * w + edge(origin + i, w)) * ch;
            const int transparent = !(ch & 1) && !p[ch - 1];
            const float r = transparent ? 1.0f : p[0] * (1.0f / 255.0f);
            const float g = ch <= 2 || transparent ? r : p[1] * (1.0f / 255.0f);
            const float b = ch <= 2 || transparent ? r : p[2] * (1.0f / 255.0f);
            if (acnet) {
                row[i] = luma(r, g, b);
            } else {
                row[3 * i] = r;
                row[3 * i + 1] = g;
                row[3 * i + 2] = b;
            }
        }
    }

    const float *kernel = m->weights;
    for (int layer = 1; layer <= m->depth; ++layer) {
        const int y = step - layer;
        if (y < 0) break;
        const int last = layer == m->depth;
        const int in = layer == 1 ? m->inputs : m->features;
        const int out = last ? m->outputs : acnet ? 8 : m->features / 2;
        const int stride = pitch * in;
        float *next = work + 3 * stride;
        const float *slope = kernel + (9 * in + 1) * out;
        if (y < h) {
            const float *a = work + (edge(y - 1, h) % 3) * stride;
            const float *b = work + (y % 3) * stride;
            const float *c = work + (edge(y + 1, h) % 3) * stride;
            for (int i = layer; i < pitch - layer; ++i) {
                const int x = edge(origin + i, w);
                const int offset = (x - origin - 1) * in;
                float s[12];
                conv(a + offset, b + offset, c + offset, kernel, in, out, s);
                if (last) {
                    reconstruct(m, s, x, y, src, dst, w, h, ch);
                    continue;
                }
                float *target = next + ((y % 3) * pitch + i) * m->features;
#ifdef LOAD
                for (int j = 0; j < out; j += 4) {
                    const Vec value = LOAD(s + j);
                    if (acnet) {
                        STORE(target + j, ADD(POS(value), MUL(NEG(value), LOAD(slope + j))));
                    } else {
                        STORE(target + j, POS(value));
                        STORE(target + j + out, MUL(NEG(value), SPLAT(-1.0f)));
                    }
                }
#else
                for (int j = 0; j < out; ++j) {
                    if (acnet) {
                        target[j] = s[j] < 0 ? s[j] * slope[j] : s[j];
                    } else {
                        target[j] = s[j] > 0 ? s[j] : 0;
                        target[j + out] = s[j] < 0 ? -s[j] : 0;
                    }
                }
#endif
            }
        }
        work = next;
        kernel = slope + (acnet && !last ? out : 0);
    }
    return step + 1 < steps || left + span < w;
}
