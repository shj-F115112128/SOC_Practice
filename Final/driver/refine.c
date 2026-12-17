/*
 * refine.c - 視差圖後處理（見 refine.h）
 *
 * 0. 時間濾波：每個像素記住一個視差與信心值。新視差相符（差 1 以內）信心增加，不符或無效則減少，
 *    信心歸零才換成新值；信心不足的不輸出。亮度變化大的地方視為移動，直接採用當下的視差，避免殘影。
 * 1. 去雜點：相鄰（上下左右）且視差差 1 以內的像素視為同一塊，面積 SPECK 以下的整塊改為無效。
 * 2. 補洞：無效像素往 8 個方向各找最近的有效值，取第 3 小。洞大多是被前景遮住的背景，
 *    背景視差較小，所以取偏小的值；不取最小，避免單一錯誤值擴散。
 * 3. 邊緣投票：每個像素在 11 x 11 範圍取 18 點（交錯排列），亮度越接近、距離越近，權重越大。
 *    候選值為自己與上下左右距離 4 的視差，各候選值累加視差差 1 以內的點的權重，取最高者。
 *    同一物體亮度相近，因此視差的邊界會靠向影像中的物體輪廓。
 */
#include <arm_neon.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "refine.h"

#define R      5                /* 投票半徑 */
#define NS     18               /* 取樣點：-5、-3 … 5 的 6 x 6 格點中交錯取一半 */
#define CO     4                /* 候選值與中心的距離 */
#define NC     5                /* 候選值個數 */
#define SPECK  60
#define C_MAX  60               /* 信心值上限；相符 +8、不符 −12、無效 −1 */
#define C_HIT  8
#define C_MISS 12
#define C_SHOW 16               /* 信心值達到才輸出 */
#define MOVE   10               /* 與上一張的亮度差超過此值視為移動 */
#define NONE   255              /* 補洞時代表「這個方向沒有有效值」 */

struct refine {
	unsigned w, h, stride;      /* stride = w + 2R：四周各補 R 像素後的列寬 */
	uint8_t *tmp;               /* (w + 2) x (h + 2)，四周一圈 0 */
	uint8_t *dir[4];            /* 往左、上、左上、右上找到的值 */
	uint8_t *pd, *pg;           /* 補邊後的視差與左影像 */
	uint32_t *stack;
	uint8_t *seen;
	int off[NS];
	uint8_t *val, *conf, *prev; /* 時間濾波：記住的視差、信心值、上一張左影像 */
	uint8_t *move;              /* (w + 2) x (h + 2)，四周一圈 0；0xFF = 移動 */
	int started;
	uint8_t lut[NS][16];        /* 權重 = 60 exp(-4i / 8 - 距離 / 5)，i = |亮度差| / 4 */
};

struct refine *refine_new(unsigned w, unsigned h)
{
	struct refine *r;
	size_t n = (size_t)w * h, np;
	int k = 0;

	if (w < 32 || h < 32 || !(r = calloc(1, sizeof(*r))))
		return NULL;
	r->w = w;
	r->h = h;
	r->stride = w + 2 * R;
	np = (size_t)r->stride * (h + 2 * R);
	r->tmp = calloc(w + 2, h + 2);
	for (int i = 0; i < 4; i++)
		r->dir[i] = malloc(n);
	r->pd = malloc(np);
	r->pg = malloc(np);
	r->stack = malloc(n * sizeof(uint32_t));
	r->seen = malloc((size_t)(w + 2) * (h + 2));
	r->val = malloc(n);
	r->conf = malloc(n);
	r->prev = malloc(n);
	r->move = calloc(w + 2, h + 2);
	if (!r->val || !r->conf || !r->prev || !r->move || !r->tmp || !r->dir[0] || !r->dir[1] || !r->dir[2] || !r->dir[3] || !r->pd || !r->pg ||
	    !r->stack || !r->seen) {
		refine_free(r);
		return NULL;
	}
	for (int dy = -R; dy <= R; dy += 2)
		for (int dx = -R; dx <= R; dx += 2) {
			if ((dx + dy) & 2)
				continue;
			r->off[k] = dy * (int)r->stride + dx;
			for (int i = 0; i < 16; i++)
				r->lut[k][i] = (uint8_t)lrint(60 * exp(-4.0 * i / 8 - sqrt(dx * dx + dy * dy) / 5));
			k++;
		}
	return r;
}

void refine_free(struct refine *r)
{
	if (!r)
		return;
	free(r->tmp);
	for (int i = 0; i < 4; i++)
		free(r->dir[i]);
	free(r->pd);
	free(r->pg);
	free(r->stack);
	free(r->seen);
	free(r->val);
	free(r->conf);
	free(r->prev);
	free(r->move);
	free(r);
}

/* 0. 時間濾波，結果寫到 out（(w + 2) x (h + 2)，四周一圈 0） */
static void temporal(struct refine *r, const uint8_t *d, const uint8_t *g, uint8_t *out)
{
	const unsigned w = r->w, h = r->h, sw = w + 2;
	const uint8x16_t zero = vdupq_n_u8(0), one = vdupq_n_u8(1), show = vdupq_n_u8(C_SHOW);

	if (!r->started) {                          /* 第一張：全部視為移動，直接採用 */
		memset(r->val, 0, (size_t)w * h);
		memset(r->conf, 0, (size_t)w * h);
		for (unsigned y = 1; y <= h; y++)
			memset(r->move + (size_t)y * sw + 1, 0xFF, w);
		r->started = 1;
	} else {
		for (unsigned y = 0; y < h; y++)
			for (unsigned x = 0; x < w; x += 16) {
				unsigned xs = x + 16 <= w ? x : w - 16;
				size_t i = (size_t)y * w + xs;

				vst1q_u8(r->move + (size_t)(y + 1) * sw + 1 + xs,
					 vcgtq_u8(vabdq_u8(vld1q_u8(g + i), vld1q_u8(r->prev + i)), vdupq_n_u8(MOVE)));
			}
	}
	memcpy(r->prev, g, (size_t)w * h);

	for (unsigned y = 0; y < h; y++) {
		uint8_t *vl = r->val + (size_t)y * w, *cf = r->conf + (size_t)y * w;
		const uint8_t *in = d + (size_t)y * w;
		uint8_t *o = out + (size_t)(y + 1) * sw + 1;
		unsigned x = 0;

		for (; x + 16 <= w; x += 16) {
			const uint8_t *m = r->move + (size_t)y * sw + x;
			uint8x16_t q = vld1q_u8(in + x), s = vld1q_u8(vl + x), c = vld1q_u8(cf + x);
			uint8x16_t mv = zero, ok = vtstq_u8(q, q), hit, miss, c1, fresh;

			for (int k = 0; k < 3; k++, m += sw)    /* 3 x 3 內有移動就算移動 */
				mv = vorrq_u8(mv, vorrq_u8(vorrq_u8(vld1q_u8(m), vld1q_u8(m + 1)), vld1q_u8(m + 2)));
			hit = vandq_u8(vandq_u8(ok, vtstq_u8(s, s)), vcleq_u8(vabdq_u8(q, s), one));
			miss = vbicq_u8(ok, hit);
			c1 = vqsubq_u8(c, vbslq_u8(miss, vdupq_n_u8(C_MISS), one));
			c1 = vbslq_u8(hit, vminq_u8(vaddq_u8(c, vdupq_n_u8(C_HIT)), vdupq_n_u8(C_MAX)), c1);
			fresh = vandq_u8(miss, vceqq_u8(c1, zero));
			s = vbslq_u8(vorrq_u8(fresh, mv), q, s);
			c1 = vbslq_u8(fresh, vdupq_n_u8(C_HIT), c1);
			c1 = vbslq_u8(mv, vandq_u8(ok, show), c1);
			s = vandq_u8(s, vtstq_u8(c1, c1));
			vst1q_u8(vl + x, s);
			vst1q_u8(cf + x, c1);
			vst1q_u8(o + x, vandq_u8(s, vcgeq_u8(c1, show)));
		}
		for (; x < w; x++) {                /* 有狀態，不能重疊處理，剩下的逐點做 */
			const uint8_t *m = r->move + (size_t)y * sw + x;
			int mv = 0, q = in[x], s = vl[x], c = cf[x];

			for (int k = 0; k < 3; k++, m += sw)
				mv |= m[0] | m[1] | m[2];
			if (mv) {
				s = q;
				c = q ? C_SHOW : 0;
			} else if (q && s && q - s <= 1 && s - q <= 1) {
				c = c + C_HIT < C_MAX ? c + C_HIT : C_MAX;
			} else {
				int dec = q ? C_MISS : 1;

				c = c > dec ? c - dec : 0;
				if (q && !c) {
					s = q;
					c = C_HIT;
				}
			}
			vl[x] = c ? s : 0;
			cf[x] = c;
			o[x] = c >= C_SHOW ? s : 0;
		}
	}
}

/* 1. 去雜點：逐塊往外擴張並計數，太小的整塊清為 0。d 四周多一圈 0，不必判斷影像邊界 */
static void despeckle(struct refine *r, uint8_t *d)
{
	const unsigned sw = r->w + 2, n = sw * (r->h + 2);
	const int nb[4] = { 1, -1, (int)sw, -(int)sw };
	uint32_t *st = r->stack;
	uint8_t *seen = r->seen;

	memset(seen, 0, n);
	for (unsigned s = sw; s < n - sw; s++) {
		unsigned head = 0, tail = 0;

		if (!d[s] || seen[s])
			continue;
		st[tail++] = s;
		seen[s] = 1;
		while (head < tail) {               /* st[0 .. tail) 保留整塊的像素序號 */
			unsigned p = st[head++];
			int v = d[p];

			for (int k = 0; k < 4; k++) {
				unsigned q = p + nb[k];

				if (!seen[q] && d[q] && (unsigned)(d[q] - v + 1) <= 2) {
					seen[q] = 1;
					st[tail++] = q;
				}
			}
		}
		if (tail <= SPECK)
			for (unsigned i = 0; i < tail; i++)
				d[st[i]] = 0;
	}
}

/* 一列：有效值（非 0）照用，無效的沿用上一列（偏移 dx）找到的值 */
static void carry_row(const uint8_t *v, const uint8_t *prev, int dx, uint8_t *out, unsigned w)
{
	unsigned x = dx > 0, end = w - (dx < 0);

	if (dx > 0)
		out[0] = v[0] ? v[0] : NONE;
	if (dx < 0)
		out[w - 1] = v[w - 1] ? v[w - 1] : NONE;
	for (; x + 16 <= end; x += 16) {
		uint8x16_t a = vld1q_u8(v + x);

		vst1q_u8(out + x, vbslq_u8(vceqq_u8(a, vdupq_n_u8(0)), vld1q_u8(prev + x - dx), a));
	}
	for (; x < end; x++)
		out[x] = v[x] ? v[x] : prev[(int)x - dx];
}

static void first_row(const uint8_t *v, uint8_t *out, unsigned w)
{
	for (unsigned x = 0; x < w; x++)
		out[x] = v[x] ? v[x] : NONE;
}

/* v：去雜點後的視差，指向第一個像素，列寬 w + 2。
 * 2. 補洞：由上往下做 4 個方向，再由下往上做另外 4 個並取第 3 小（不足 3 個時取最大的有效值） */
static void fill8(struct refine *r, const uint8_t *v, uint8_t *out)
{
	const unsigned w = r->w, h = r->h;
	uint8_t buf[2][3][w], right[w], last;

	for (unsigned y = 0; y < h; y++) {
		const uint8_t *s = v + (size_t)y * (w + 2);
		size_t o = (size_t)y * w;

		last = NONE;
		for (unsigned x = 0; x < w; x++)
			r->dir[0][o + x] = last = s[x] ? s[x] : last;
		for (int k = 1; k < 4; k++) {
			static const int dx[4] = { 0, 0, 1, -1 };

			if (y)
				carry_row(s, r->dir[k] + o - w, dx[k], r->dir[k] + o, w);
			else
				first_row(s, r->dir[k], w);
		}
	}
	for (unsigned y = h; y-- > 0;) {
		const uint8_t *s = v + (size_t)y * (w + 2);
		uint8_t (*cur)[w] = buf[y & 1], (*below)[w] = buf[~y & 1];
		size_t o = (size_t)y * w;

		last = NONE;
		for (unsigned x = w; x-- > 0;)
			right[x] = last = s[x] ? s[x] : last;
		for (int k = 0; k < 3; k++)
			if (y + 1 < h)
				carry_row(s, below[k], k == 0 ? 0 : k == 1 ? 1 : -1, cur[k], w);
			else
				first_row(s, cur[k], w);
		for (unsigned x = 0; x < w; x += 16) {
			unsigned xs = x + 16 <= w ? x : w - 16;
			const uint8_t *src[8] = {
				r->dir[0] + o, r->dir[1] + o, r->dir[2] + o, r->dir[3] + o,
				right, cur[0], cur[1], cur[2],
			};
			/* a ≤ b ≤ c：目前為止最小的 3 個 */
			uint8x16_t a = vdupq_n_u8(NONE), b = a, c = a, none = a, t;

			for (int k = 0; k < 8; k++) {
				uint8x16_t q = vld1q_u8(src[k] + xs);

				t = vmaxq_u8(a, q);
				a = vminq_u8(a, q);
				q = vmaxq_u8(b, t);
				b = vminq_u8(b, t);
				c = vminq_u8(c, q);
			}
			c = vbslq_u8(vceqq_u8(c, none), b, c);
			c = vbslq_u8(vceqq_u8(c, none), a, c);
			vst1q_u8(out + o + xs, vbicq_u8(c, vceqq_u8(c, none)));
		}
	}
}

/* 四周複製邊緣像素 R 個，投票時不必判斷邊界 */
static void pad(const struct refine *r, const uint8_t *in, uint8_t *out)
{
	const unsigned w = r->w, h = r->h, st = r->stride;

	for (unsigned y = 0; y < h; y++) {
		uint8_t *o = out + (size_t)(y + R) * st;

		memset(o, in[(size_t)y * w], R);
		memcpy(o + R, in + (size_t)y * w, w);
		memset(o + R + w, in[(size_t)y * w + w - 1], R);
	}
	for (unsigned y = 0; y < R; y++) {
		memcpy(out + (size_t)y * st, out + (size_t)R * st, st);
		memcpy(out + (size_t)(h + R + y) * st, out + (size_t)(h + R - 1) * st, st);
	}
}

/* 3. 邊緣投票，第 y0 ~ y1 - 1 列，一次 16 個像素 */
static void vote(const struct refine *r, uint8_t *out, unsigned y0, unsigned y1)
{
	const int st = r->stride, w = r->w;
	const int co[NC] = { 0, -CO, CO, -CO * st, CO * st };
	const uint8x16_t one = vdupq_n_u8(1), c15 = vdupq_n_u8(15);

	for (unsigned y = y0; y < y1; y++)
		for (int x = 0; x < w; x += 16) {
			int xs = x + 16 <= w ? x : w - 16;
			const uint8_t *d = r->pd + (size_t)(y + R) * st + R + xs;
			const uint8_t *g = r->pg + (size_t)(y + R) * st + R + xs;
			uint8x16_t c[NC], g0 = vld1q_u8(g), diff = vdupq_n_u8(0), best;
			uint16x8_t lo[NC], hi[NC], blo, bhi;
			uint8x8_t any;

			for (int j = 0; j < NC; j++) {
				c[j] = vld1q_u8(d + co[j]);
				diff = vmaxq_u8(diff, vabdq_u8(c[j], c[0]));
				lo[j] = hi[j] = vdupq_n_u16(0);
			}
			/* 16 個像素的候選值都和自己差 1 以內：附近沒有邊界，保留原值 */
			diff = vcgtq_u8(diff, one);
			any = vorr_u8(vget_low_u8(diff), vget_high_u8(diff));
			if (!vget_lane_u64(vreinterpret_u64_u8(any), 0)) {
				vst1q_u8(out + (size_t)y * w + xs, c[0]);
				continue;
			}
			/* 權重最大 60，每 4 點先以 8 bit 累加（最大 240），再加進 16 bit */
			for (int k = 0; k < NS; k += 4) {
				uint8x16_t s0 = vdupq_n_u8(0), s1 = s0, s2 = s0, s3 = s0, s4 = s0;

				for (int m = k; m < k + 4 && m < NS; m++) {
					uint8x16_t q = vld1q_u8(d + r->off[m]);
					uint8x16_t i = vminq_u8(vshrq_n_u8(vabdq_u8(vld1q_u8(g + r->off[m]), g0), 2), c15);
					uint8x8x2_t t = { { vld1_u8(r->lut[m]), vld1_u8(r->lut[m] + 8) } };
					uint8x16_t wt = vcombine_u8(vtbl2_u8(t, vget_low_u8(i)), vtbl2_u8(t, vget_high_u8(i)));

#define ADD(s, j) s = vaddq_u8(s, vandq_u8(wt, vcleq_u8(vabdq_u8(q, c[j]), one)))
					ADD(s0, 0);
					ADD(s1, 1);
					ADD(s2, 2);
					ADD(s3, 3);
					ADD(s4, 4);
#undef ADD
				}
#define ACC(s, j) lo[j] = vaddw_u8(lo[j], vget_low_u8(s)), hi[j] = vaddw_u8(hi[j], vget_high_u8(s))
				ACC(s0, 0);
				ACC(s1, 1);
				ACC(s2, 2);
				ACC(s3, 3);
				ACC(s4, 4);
#undef ACC
			}
			best = c[0];
			blo = lo[0];
			bhi = hi[0];
			for (int j = 1; j < NC; j++) {      /* 同分時保留較前面的候選值 */
				uint8x16_t gt = vcombine_u8(vmovn_u16(vcgtq_u16(lo[j], blo)), vmovn_u16(vcgtq_u16(hi[j], bhi)));

				best = vbslq_u8(gt, c[j], best);
				blo = vmaxq_u16(blo, lo[j]);
				bhi = vmaxq_u16(bhi, hi[j]);
			}
			vst1q_u8(out + (size_t)y * w + xs, best);
		}
}

struct job {
	const struct refine *r;
	uint8_t *out;
	unsigned y0, y1;
};

static void *vote_thread(void *arg)
{
	struct job *j = arg;

	vote(j->r, j->out, j->y0, j->y1);
	return NULL;
}

void refine_run(struct refine *r, const uint8_t *disp, const uint8_t *guide, uint8_t *out)
{
	struct job j = { r, out, r->h / 2, r->h };
	pthread_t th;
	int threaded;

	temporal(r, disp, guide, r->tmp);
	despeckle(r, r->tmp);
	fill8(r, r->tmp + r->w + 3, out);
	pad(r, out, r->pd);
	pad(r, guide, r->pg);
	threaded = pthread_create(&th, NULL, vote_thread, &j) == 0;
	vote(r, out, 0, r->h / 2);
	if (threaded)
		pthread_join(th, NULL);
	else
		vote_thread(&j);
}
