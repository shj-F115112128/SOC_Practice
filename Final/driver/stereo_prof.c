/*
 * stereo_prof.c - 立體匹配的軟體效能分析（profiling）：在 ARM 上以軟體執行，量測每個步驟的時間
 *
 *   stereo_prof L.bin R.bin -w W -h H [-A] [-N] [-e EXP.bin] [-n RUNS]
 *
 *   L、R    左右圖，8-bit 灰階 raw（model/stereo_golden.py bin 產生）
 *   -A      9x9 代價聚合
 *   -N      NEON 版本（SIMD，一次處理 8 ~ 16 個 d）；不加為一般 C
 *   -e EXP  參考模型的視差圖，逐像素比較，確認量測的演算法與硬體相同
 *   -n RUNS 執行次數（預設 3），印平均值
 *
 * 不需要 stereo_ip 或 driver。單執行緒，D = 128。
 * 步驟與硬體模組對應：Census = census5x5、Hamming = hamming24 x128、聚合 = cost_aggr9、WTA = wta。
 * 代價以 [x][d] 排列，逐列處理；聚合與硬體相同，直向、橫向都用「加新減舊」，運算量與視窗大小無關。
 */
#include <arm_neon.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define D 128
#define R 4                       /* 聚合半徑：9x9 */
#define NROW (2 * R + 1)

enum { T_CENSUS, T_HAMMING, T_AGGR, T_WTA, T_NUM };
static const char *const name[T_NUM] = { "Census", "Hamming", "Aggregation", "WTA" };

static double now_us(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

static uint8_t *load(const char *path, size_t n)
{
	FILE *f = fopen(path, "rb");
	uint8_t *p = malloc(n);

	if (!f || !p || fread(p, 1, n, f) != n) {
		fprintf(stderr, "%s: cannot read %zu bytes\n", path, n);
		exit(1);
	}
	fclose(f);
	return p;
}

static void *zalloc(size_t n)
{
	void *p = NULL;

	if (posix_memalign(&p, 64, n)) {
		perror("memory");
		exit(1);
	}
	memset(p, 0, n);
	return p;
}

/* 24 個鄰居的位移，順序與硬體的 bit 23 ... 0 相同 */
static const int8_t nb[24][2] = {
	{-2, -2}, {-2, -1}, {-2, 0}, {-2, 1}, {-2, 2}, {-1, -2}, {-1, -1}, {-1, 0}, {-1, 1}, {-1, 2}, {0, -2}, {0, -1},
	{0, 1}, {0, 2}, {1, -2}, {1, -1}, {1, 0}, {1, 1}, {1, 2}, {2, -2}, {2, -1}, {2, 0}, {2, 1}, {2, 2}
};

/* ---------------- 一般 C ---------------- */

static void census_c(const uint8_t *img, uint32_t *out, int w, int h)
{
	int x, y, dx, dy;

	for (y = 2; y < h - 2; y++)
		for (x = 2; x < w - 2; x++) {
			const uint8_t *p = img + y * w + x;
			uint32_t acc = 0;

			for (dy = -2; dy <= 2; dy++)
				for (dx = -2; dx <= 2; dx++)
					if (dy || dx)
						acc = (acc << 1) | (p[dy * w + dx] < *p);
			out[y * w + x] = acc;
		}
}

static void hamming_c(const uint32_t *cl, const uint32_t *cr, uint8_t *cost, int w)
{
	int x, d;

	for (x = 2; x < w - 2; x++)
		for (d = 0; d < D; d++)
			cost[x * D + d] = x - d < 2 ? 31 : __builtin_popcount(cl[x] ^ cr[x - d]);
}

/* V：9 列的和；A：橫向 9 行的和（輸出到 sum，供 WTA 使用） */
static void aggr_c(const uint8_t *add, const uint8_t *sub, uint16_t *V, uint16_t *sum, int w)
{
	uint16_t A[D] = { 0 };
	int x, d, i;

	for (i = 2 * D; i < (w - 2) * D; i++)
		V[i] += add[i] - sub[i];
	for (x = 2; x < w - 2 + R; x++) {
		const uint16_t *in = V + x * D, *old = x - NROW >= 2 ? V + (x - NROW) * D : NULL;

		for (d = 0; d < D; d++)
			A[d] += (x < w - 2 ? in[d] : 0) - (old ? old[d] : 0);
		if (x - R >= 2)
			memcpy(sum + (x - R) * D, A, sizeof(A));
	}
}

static void wta8_c(const uint8_t *cost, uint8_t *disp, int w)
{
	int x, d;

	for (x = 2; x < w - 2; x++) {
		const uint8_t *c = cost + x * D;
		unsigned best = c[0], bd = 0;

		for (d = 1; d < D; d++)
			if (c[d] < best) {
				best = c[d];
				bd = d;
			}
		disp[x] = bd;
	}
}

static void wta16_c(const uint16_t *cost, uint8_t *disp, int w)
{
	int x, d;

	for (x = 2; x < w - 2; x++) {
		const uint16_t *c = cost + x * D;
		unsigned best = c[0], bd = 0;

		for (d = 1; d < D; d++)
			if (c[d] < best) {
				best = c[d];
				bd = d;
			}
		disp[x] = bd;
	}
}

/* ---------------- NEON ---------------- */

/* 特徵碼拆成 3 個 8-bit 平面；rev = 1 時左右倒放，讓 x - d 隨 d 增加而往後讀 */
static void census_n(const uint8_t *img, uint8_t *const pl[3], int w, int h, int rev)
{
	int x, y, k, b;
	uint8_t tmp[16];

	for (y = 2; y < h - 2; y++)
		for (x = 2; x < w - 2; x += 16) {
			int x0 = x + 16 <= w - 2 ? x : w - 2 - 16;
			const uint8_t *p = img + y * w + x0;
			uint8x16_t c = vld1q_u8(p);

			for (k = 0; k < 3; k++) {
				uint8x16_t acc = vdupq_n_u8(0);

				for (b = 0; b < 8; b++) {
					const int8_t *o = nb[k * 8 + b];

					acc = vsubq_u8(vaddq_u8(acc, acc), vcltq_u8(vld1q_u8(p + o[0] * w + o[1]), c));
				}
				if (rev) {
					acc = vrev64q_u8(acc);
					acc = vcombine_u8(vget_high_u8(acc), vget_low_u8(acc));
					vst1q_u8(tmp, acc);
					memcpy(pl[k] + y * w + (w - 1 - x0 - 15), tmp, 16);
				} else {
					vst1q_u8(pl[k] + y * w + x0, acc);
				}
			}
		}
}

static void hamming_n(uint8_t *const l[3], uint8_t *const r[3], int y, uint8_t *cost, int w)
{
	int x, d, v;

	for (x = 2; x < w - 2; x++) {
		const uint8_t *r0 = r[0] + y * w + w - 1 - x, *r1 = r[1] + y * w + w - 1 - x, *r2 = r[2] + y * w + w - 1 - x;
		uint8x16_t a = vdupq_n_u8(l[0][y * w + x]), b = vdupq_n_u8(l[1][y * w + x]), c = vdupq_n_u8(l[2][y * w + x]);
		uint8_t *o = cost + x * D;

		v = x - 1 < D ? x - 1 : D;                        /* d < v 有效（x - d >= 2） */
		for (d = 0; d < v; d += 16)
			vst1q_u8(o + d, vaddq_u8(vaddq_u8(vcntq_u8(veorq_u8(a, vld1q_u8(r0 + d))),
							  vcntq_u8(veorq_u8(b, vld1q_u8(r1 + d)))),
						 vcntq_u8(veorq_u8(c, vld1q_u8(r2 + d)))));
		if (v < D)
			memset(o + v, 31, D - v);
	}
}

static void aggr_n(const uint8_t *add, const uint8_t *sub, uint16_t *V, uint16_t *sum, int w)
{
	static uint16_t zero[D] __attribute__((aligned(16)));
	uint16_t A[D] __attribute__((aligned(16))) = { 0 };
	int x, d, i;

	for (i = 2 * D; i < (w - 2) * D; i += 16) {
		uint8x16_t a = vld1q_u8(add + i), s = vld1q_u8(sub + i);

		vst1q_u16(V + i, vsubw_u8(vaddw_u8(vld1q_u16(V + i), vget_low_u8(a)), vget_low_u8(s)));
		vst1q_u16(V + i + 8, vsubw_u8(vaddw_u8(vld1q_u16(V + i + 8), vget_high_u8(a)), vget_high_u8(s)));
	}
	for (x = 2; x < w - 2 + R; x++) {
		const uint16_t *in = x < w - 2 ? V + x * D : zero, *old = x - NROW >= 2 ? V + (x - NROW) * D : zero;
		uint16_t *o = x - R >= 2 ? sum + (x - R) * D : sum;

		for (d = 0; d < D; d += 8) {
			uint16x8_t t = vsubq_u16(vaddq_u16(vld1q_u16(A + d), vld1q_u16(in + d)), vld1q_u16(old + d));

			vst1q_u16(A + d, t);
			vst1q_u16(o + d, t);
		}
	}
}

/* 先求最小值，再找第一個等於最小值的 d（同分取較小的 d） */
static void wta8_n(const uint8_t *cost, uint8_t *disp, int w)
{
	int x, d;

	for (x = 2; x < w - 2; x++) {
		const uint8_t *c = cost + x * D;
		uint8x16_t m = vld1q_u8(c);
		uint8x8_t q;

		for (d = 16; d < D; d += 16)
			m = vminq_u8(m, vld1q_u8(c + d));
		q = vmin_u8(vget_low_u8(m), vget_high_u8(m));
		q = vpmin_u8(q, q);
		q = vpmin_u8(q, q);
		q = vpmin_u8(q, q);
		disp[x] = (const uint8_t *)memchr(c, vget_lane_u8(q, 0), D) - c;
	}
}

static void wta16_n(const uint16_t *cost, uint8_t *disp, int w)
{
	int x, d;

	for (x = 2; x < w - 2; x++) {
		const uint16_t *c = cost + x * D;
		uint16x8_t m = vld1q_u16(c);
		uint16x4_t q;
		unsigned best;

		for (d = 8; d < D; d += 8)
			m = vminq_u16(m, vld1q_u16(c + d));
		q = vmin_u16(vget_low_u16(m), vget_high_u16(m));
		q = vpmin_u16(q, q);
		q = vpmin_u16(q, q);
		best = vget_lane_u16(q, 0);
		for (d = 0; c[d] != best; d++)
			;
		disp[x] = d;
	}
}

/* ---------------- 整張影像 ---------------- */

static void run(const uint8_t *l, const uint8_t *r, uint8_t *disp, int w, int h, int agg, int neon, double *t)
{
	size_t n = (size_t)w * h, rowsz = (size_t)w * D;
	uint32_t *cl = zalloc(n * 4), *cr = zalloc(n * 4);
	uint8_t *pl[3], *pr[3];
	uint8_t *ring = zalloc(rowsz * (NROW + 1)), *none = zalloc(rowsz);
	uint16_t *V = zalloc(rowsz * 2), *sum = zalloc(rowsz * 2);
	double t0, t1;
	int y, k, yc;

	for (k = 0; k < 3; k++) {
		pl[k] = zalloc(n + 2 * D);
		pr[k] = zalloc(n + 2 * D);
	}
	memset(disp, 0, n);

	t0 = now_us();
	if (neon) {
		census_n(l, pl, w, h, 0);
		census_n(r, pr, w, h, 1);
	} else {
		census_c(l, cl, w, h);
		census_c(r, cr, w, h);
	}
	t[T_CENSUS] += now_us() - t0;

	/* y：代價的列；聚合時輸出的中心列 yc = y - R */
	for (y = 2; y < h - 2 + (agg ? R : 0); y++) {
		uint8_t *cost = ring + (y % (NROW + 1)) * rowsz;
		const uint8_t *add = y < h - 2 ? cost : none;
		const uint8_t *sub = y - NROW >= 2 ? ring + ((y - NROW) % (NROW + 1)) * rowsz : none;

		t0 = now_us();
		if (y < h - 2) {
			if (neon)
				hamming_n(pl, pr, y, cost, w);
			else
				hamming_c(cl + y * w, cr + y * w, cost, w);
		}
		t1 = now_us();
		t[T_HAMMING] += t1 - t0;
		yc = y;
		if (agg) {
			(neon ? aggr_n : aggr_c)(add, sub, V, sum, w);
			t0 = t1;
			t1 = now_us();
			t[T_AGGR] += t1 - t0;
			yc = y - R;
		}
		if (yc < 2)
			continue;
		if (agg)
			(neon ? wta16_n : wta16_c)(sum, disp + yc * w, w);
		else
			(neon ? wta8_n : wta8_c)(cost, disp + yc * w, w);
		t[T_WTA] += now_us() - t1;
	}
	free(cl); free(cr); free(ring); free(none); free(V); free(sum);
	for (k = 0; k < 3; k++) {
		free(pl[k]);
		free(pr[k]);
	}
}

int main(int argc, char **argv)
{
	const char *ep = NULL;
	int w = 0, h = 0, agg = 0, neon = 0, runs = 3, i, k;
	double t[T_NUM] = { 0 }, tot = 0;
	uint8_t *l, *r, *disp;
	size_t n, bad = 0, p;

	for (i = 3; i < argc; i++) {
		if (!strcmp(argv[i], "-A"))
			agg = 1;
		else if (!strcmp(argv[i], "-N"))
			neon = 1;
		else if (i + 1 < argc && !strcmp(argv[i], "-w"))
			w = atoi(argv[++i]);
		else if (i + 1 < argc && !strcmp(argv[i], "-h"))
			h = atoi(argv[++i]);
		else if (i + 1 < argc && !strcmp(argv[i], "-n"))
			runs = atoi(argv[++i]);
		else if (i + 1 < argc && !strcmp(argv[i], "-e"))
			ep = argv[++i];
		else
			w = -1;
	}
	if (argc < 3 || w < 24 || h < 12 || w > 1280 || h > 1280 || runs < 1) {
		fprintf(stderr, "usage: stereo_prof L.bin R.bin -w W -h H [-A] [-N] [-e EXP.bin] [-n RUNS]\n");
		return 2;
	}
	n = (size_t)w * h;
	l = load(argv[1], n);
	r = load(argv[2], n);
	disp = zalloc(n);

	for (k = 0; k < runs; k++)
		run(l, r, disp, w, h, agg, neon, t);
	for (k = 0; k < T_NUM; k++)
		tot += t[k] / runs;
	printf("%dx%d D %d, %s, aggregation %s, average of %d runs\n", w, h, D, neon ? "NEON" : "C", agg ? "9x9" : "off", runs);
	for (k = 0; k < T_NUM; k++)
		if (k != T_AGGR || agg)
			printf("  %-12s %9.2f ms  %5.1f %%\n", name[k], t[k] / runs / 1e3, 100 * t[k] / runs / tot);
	printf("  %-12s %9.2f ms\n", "Total", tot / 1e3);
	if (ep) {
		uint8_t *e = load(ep, n);

		for (p = 0; p < n; p++)
			bad += e[p] != disp[p];
		printf("  vs golden: %zu / %zu pixels differ  RESULT %s\n", bad, n, bad ? "FAIL" : "PASS");
	}
	return bad != 0;
}
