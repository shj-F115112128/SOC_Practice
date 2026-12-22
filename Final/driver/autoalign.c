/*
 * autoalign.c - 開機自動對齊，說明見 autoalign.h
 */
#include "autoalign.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PR      5              /* patch 半徑：11 x 11 */
#define CELL    16             /* 每格最多一個角點 */
#define MAP_OUT 0xFFFFFFFFu

/* Shi-Tomasi：5 x 5 視窗內梯度結構張量的最小特徵值 */
static float corner_score(const uint8_t *I, unsigned w, int x, int y)
{
	float a = 0, b = 0, c = 0;

	for (int v = -2; v <= 2; v++)
		for (int u = -2; u <= 2; u++) {
			const uint8_t *p = I + (size_t)(y + v) * w + (x + u);
			float gx = (float)p[1] - p[-1];
			float gy = (float)p[w] - p[-(int)w];

			a += gx * gx;
			b += gx * gy;
			c += gy * gy;
		}
	return (a + c) / 2 - sqrtf((a - c) * (a - c) / 4 + b * b);
}

/* 11 x 11 去平均 SAD：左 patch 已減去平均（lp），右 patch 在 (xr, yr) */
static unsigned zsad(const int16_t *lp, const uint8_t *R, unsigned w, int xr, int yr)
{
	int sum = 0;
	unsigned s = 0;

	for (int v = -PR; v <= PR; v++) {
		const uint8_t *r = R + (size_t)(yr + v) * w + xr - PR;

		for (int u = 0; u < 2 * PR + 1; u++)
			sum += r[u];
	}
	sum = (sum + 60) / 121;
	for (int v = -PR, k = 0; v <= PR; v++) {
		const uint8_t *r = R + (size_t)(yr + v) * w + xr - PR;

		for (int u = 0; u < 2 * PR + 1; u++, k++)
			s += (unsigned)abs(lp[k] - (r[u] - sum));
	}
	return s;
}

int align_collect(struct align_pts *p, const uint8_t *L, const uint8_t *R, unsigned w, unsigned h, unsigned dmax)
{
	const int m = PR + ALIGN_DY + 3;       /* 邊界：patch + 垂直搜尋 + 梯度 */
	unsigned *cost = malloc(sizeof(unsigned) * (dmax + 1) * (2 * ALIGN_DY + 1));
	int added = 0;

	if (!cost)
		return 0;
	for (int cy = m; cy + CELL <= (int)h - m; cy += CELL)
		for (int cx = m; cx + CELL <= (int)w - m; cx += CELL) {
			float best = 0;
			int bx = -1, by = -1;
			int16_t lp[121];
			int sum = 0;

			/* 1. 本格最強角點；太弱（平坦區）不取 */
			for (int y = cy; y < cy + CELL; y += 2)
				for (int x = cx; x < cx + CELL; x += 2) {
					float s = corner_score(L, w, x, y);

					if (s > best) {
						best = s;
						bx = x;
						by = y;
					}
				}
			if (bx < 0 || best < 1500.0f || p->n >= ALIGN_MAXP)
				continue;

			/* 2. 搜尋：d = 0 ~ dmax（xr = x − d 需留 patch 邊界）、dy = ±ALIGN_DY */
			for (int v = -PR, k = 0; v <= PR; v++)
				for (int u = -PR; u <= PR; u++, k++)
					sum += L[(size_t)(by + v) * w + bx + u];
			sum = (sum + 60) / 121;
			for (int v = -PR, k = 0; v <= PR; v++)
				for (int u = -PR; u <= PR; u++, k++)
					lp[k] = (int16_t)(L[(size_t)(by + v) * w + bx + u] - sum);

			int nd = (int)dmax;
			if (bx - nd < PR)
				nd = bx - PR;
			unsigned bc = ~0u;
			int bd = 0, bv = 0;
			for (int v = -ALIGN_DY; v <= ALIGN_DY; v++)
				for (int d = 0; d <= nd; d++) {
					unsigned c = zsad(lp, R, w, bx - d, by + v);

					cost[(v + ALIGN_DY) * (dmax + 1) + d] = c;
					if (c < bc) {
						bc = c;
						bd = d;
						bv = v;
					}
				}
			/* 唯一性：最佳值與 (bd ± 1, bv ± 1) 以外的次佳值比 */
			unsigned sc = ~0u;
			for (int v = -ALIGN_DY; v <= ALIGN_DY; v++)
				for (int d = 0; d <= nd; d++)
					if ((abs(d - bd) > 1 || abs(v - bv) > 1) && cost[(v + ALIGN_DY) * (dmax + 1) + d] < sc)
						sc = cost[(v + ALIGN_DY) * (dmax + 1) + d];
			if (bv == -ALIGN_DY || bv == ALIGN_DY || (double)bc > 0.7 * sc)
				continue;

			/* 3. 垂直次像素：拋物線 */
			double c0 = cost[(bv - 1 + ALIGN_DY) * (dmax + 1) + bd];
			double c1 = bc;
			double c2 = cost[(bv + 1 + ALIGN_DY) * (dmax + 1) + bd];
			double den = c0 - 2 * c1 + c2, off = den > 0 ? 0.5 * (c0 - c2) / den : 0;

			p->x[p->n] = (float)bx;
			p->y[p->n] = (float)by;
			p->dy[p->n] = (float)(bv + off);
			p->n++;
			added++;
		}
	free(cost);
	return added;
}

/* 3 x 3 最小平方：A = [x y 1]，只用 sel 標記的點 */
static int lsq3(const struct align_pts *p, const unsigned char *sel, double c[3])
{
	double M[3][4] = { { 0 } };

	for (unsigned i = 0; i < p->n; i++) {
		double r[3] = { p->x[i], p->y[i], 1 };

		if (sel && !sel[i])
			continue;
		for (int a = 0; a < 3; a++) {
			for (int b = 0; b < 3; b++)
				M[a][b] += r[a] * r[b];
			M[a][3] += r[a] * p->dy[i];
		}
	}
	for (int k = 0; k < 3; k++) {              /* 高斯消去（部分樞軸） */
		int piv = k;

		for (int i = k + 1; i < 3; i++)
			if (fabs(M[i][k]) > fabs(M[piv][k]))
				piv = i;
		if (fabs(M[piv][k]) < 1e-9)
			return -1;
		for (int j = 0; j < 4; j++) {
			double t = M[k][j];

			M[k][j] = M[piv][j];
			M[piv][j] = t;
		}
		for (int i = 0; i < 3; i++)
			if (i != k) {
				double f = M[i][k] / M[k][k];

				for (int j = k; j < 4; j++)
					M[i][j] -= f * M[k][j];
			}
	}
	for (int k = 0; k < 3; k++)
		c[k] = M[k][3] / M[k][k];
	return 0;
}

static int cmp_f(const void *a, const void *b)
{
	float x = *(const float *)a, y = *(const float *)b;

	return x < y ? -1 : x > y;
}

static double median_abs(float *v, unsigned n)
{
	if (!n)
		return 0;
	for (unsigned i = 0; i < n; i++)
		v[i] = fabsf(v[i]);
	qsort(v, n, sizeof(float), cmp_f);
	return n % 2 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

int align_fit(const struct align_pts *p, double c[3], double *med_before, double *med_after)
{
	unsigned n = p->n, best_n = 0;
	unsigned char *sel = calloc(n ? n : 1, 1), *bsel = calloc(n ? n : 1, 1);
	float *tmp = malloc(sizeof(float) * (n ? n : 1));
	unsigned seed = 12345;
	int ret = -1;

	c[0] = c[1] = c[2] = 0;
	if (!sel || !bsel || !tmp || n < 20)
		goto out;
	memcpy(tmp, p->dy, sizeof(float) * n);
	*med_before = median_abs(tmp, n);

	/* RANSAC：每次取 3 點解平面，數 |dy − fit| < 1 的點 */
	for (int it = 0; it < 500; it++) {
		struct align_pts s3;
		double t[3];
		unsigned cnt = 0;

		s3.n = 3;
		for (int k = 0; k < 3; k++) {
			seed = seed * 1103515245u + 12345u;
			unsigned i = (seed >> 8) % n;

			s3.x[k] = p->x[i];
			s3.y[k] = p->y[i];
			s3.dy[k] = p->dy[i];
		}
		if (lsq3(&s3, NULL, t) < 0)
			continue;
		for (unsigned i = 0; i < n; i++) {
			sel[i] = fabs(t[0] * p->x[i] + t[1] * p->y[i] + t[2] - p->dy[i]) < 1.0;
			cnt += sel[i];
		}
		if (cnt > best_n) {
			best_n = cnt;
			memcpy(bsel, sel, n);
		}
	}
	if (best_n < 10)
		goto out;
	/* 逐步縮小容許誤差重新擬合（同 realign.py） */
	const double tol[3] = { 1.0, 0.5, 0.5 };
	for (int r = 0; r < 3; r++) {
		if (lsq3(p, bsel, c) < 0)
			goto out;
		best_n = 0;
		for (unsigned i = 0; i < n; i++) {
			bsel[i] = fabs(c[0] * p->x[i] + c[1] * p->y[i] + c[2] - p->dy[i]) < tol[r];
			best_n += bsel[i];
		}
		if (best_n < 10)
			goto out;
	}
	if (lsq3(p, bsel, c) < 0)
		goto out;
	unsigned k = 0;
	for (unsigned i = 0; i < n; i++)
		if (bsel[i])
			tmp[k++] = (float)(c[0] * p->x[i] + c[1] * p->y[i] + c[2] - p->dy[i]);
	*med_after = median_abs(tmp, k);
	ret = (int)best_n;
out:
	free(sel);
	free(bsel);
	free(tmp);
	return ret;
}

void align_apply(uint32_t *srm, unsigned w, unsigned h, const double c[3])
{
	size_t n = (size_t)w * h;
	float *fx = malloc(sizeof(float) * n), *fy = malloc(sizeof(float) * n);

	if (!fx || !fy)
		goto out;
	/* SRM2 → 原圖浮點座標；影像外為 NAN */
	for (size_t i = 0; i < n; i++) {
		uint32_t m = srm[i];

		if (m == MAP_OUT) {
			fx[i] = fy[i] = NAN;
			continue;
		}
		fx[i] = (float)((m & 0xFFFFFF) % w) + ((m >> 24) & 15) / 16.0f;
		fy[i] = (float)((m & 0xFFFFFF) / w) + (m >> 28) / 16.0f;
	}
	for (unsigned y = 0; y < h; y++)
		for (unsigned x = 0; x < w; x++) {
			double sy = y + c[0] * x + c[1] * y + c[2];
			int y0 = (int)floor(sy);
			double t = sy - y0;
			uint32_t e = MAP_OUT;

			if (y0 >= 0 && y0 + 1 < (int)h) {
				float ax = fx[(size_t)y0 * w + x], ay = fy[(size_t)y0 * w + x];
				float bx = fx[(size_t)(y0 + 1) * w + x], by = fy[(size_t)(y0 + 1) * w + x];

				if (!isnan(ax) && !isnan(bx)) {
					double mx = ax + t * (bx - ax), my = ay + t * (by - ay);
					/* 與 stereo_calib.py to_bilinear_map 相同的編碼 */
					long qx = lround(mx * 16), qy = lround(my * 16);
					long x0 = qx / 16, y0b = qy / 16;

					if (mx >= -0.5 && mx <= w - 0.5 && my >= -0.5 && my <= h - 0.5) {
						if (qx < 0) qx = 0;
						if (qy < 0) qy = 0;
						x0 = qx / 16;
						y0b = qy / 16;
						if (x0 > (long)w - 2) x0 = w - 2;
						if (y0b > (long)h - 2) y0b = h - 2;
						long frx = qx - 16 * x0, fry = qy - 16 * y0b;
						if (frx > 15) frx = 15;
						if (fry > 15) fry = 15;
						e = (uint32_t)(y0b * w + x0) | (uint32_t)frx << 24 | (uint32_t)fry << 28;
					}
				}
			}
			/* 新值暫存在 fx/fy 之外：直接寫回 srm（之後不再讀舊值的這一格） */
			srm[(size_t)y * w + x] = e;
		}
out:
	free(fx);
	free(fy);
}

/* SRM2 → 原圖浮點座標；影像外為 NAN */
static void srm_decode(const uint32_t *srm, unsigned w, size_t n, float *fx, float *fy)
{
	for (size_t i = 0; i < n; i++) {
		uint32_t m = srm[i];

		if (m == MAP_OUT) {
			fx[i] = fy[i] = NAN;
			continue;
		}
		fx[i] = (float)((m & 0xFFFFFF) % w) + ((m >> 24) & 15) / 16.0f;
		fy[i] = (float)((m & 0xFFFFFF) / w) + (m >> 28) / 16.0f;
	}
}

/* 原圖浮點座標 → SRM2 項目（與 stereo_calib.py to_bilinear_map 相同的編碼） */
static uint32_t srm_encode(double mx, double my, unsigned w, unsigned h)
{
	long qx, qy, x0, y0, frx, fry;

	if (!(mx >= -0.5 && mx <= w - 0.5 && my >= -0.5 && my <= h - 0.5))
		return MAP_OUT;
	qx = lround((mx < 0 ? 0 : mx) * 16);
	qy = lround((my < 0 ? 0 : my) * 16);
	x0 = qx / 16;
	y0 = qy / 16;
	if (x0 > (long)w - 2)
		x0 = w - 2;
	if (y0 > (long)h - 2)
		y0 = h - 2;
	frx = qx - 16 * x0;
	fry = qy - 16 * y0;
	if (frx > 15)
		frx = 15;
	if (fry > 15)
		fry = 15;
	return (uint32_t)(y0 * w + x0) | (uint32_t)frx << 24 | (uint32_t)fry << 28;
}

/* 在浮點查表 (fx, fy) 上以雙線性內插取 (x, y) 的原圖座標；四個鄰點都需有效 */
static int sample(const float *fx, const float *fy, unsigned w, unsigned h, double x, double y,
		  double *mx, double *my)
{
	int x0 = (int)floor(x), y0 = (int)floor(y);
	double tx = x - x0, ty = y - y0;
	size_t i;

	if (x0 < 0 || y0 < 0 || x0 + 1 >= (int)w || y0 + 1 >= (int)h) {
		/* 剛好落在最後一列 / 行上 */
		if (x0 == (int)w - 1 && tx < 1e-9)
			x0--, tx = 1;
		if (y0 == (int)h - 1 && ty < 1e-9)
			y0--, ty = 1;
		if (x0 < 0 || y0 < 0 || x0 + 1 >= (int)w || y0 + 1 >= (int)h)
			return 0;
	}
	i = (size_t)y0 * w + x0;
	if (isnan(fx[i]) || isnan(fx[i + 1]) || isnan(fx[i + w]) || isnan(fx[i + w + 1]))
		return 0;
	*mx = (1 - ty) * ((1 - tx) * fx[i] + tx * fx[i + 1]) + ty * ((1 - tx) * fx[i + w] + tx * fx[i + w + 1]);
	*my = (1 - ty) * ((1 - tx) * fy[i] + tx * fy[i + 1]) + ty * ((1 - tx) * fy[i + w] + tx * fy[i + w + 1]);
	return 1;
}

/* 放大 s 倍後是否每個輸出像素都有效（且編碼後仍在影像內） */
static int zoom_ok(const float *fx, const float *fy, unsigned w, unsigned h, double s)
{
	double cx = (w - 1) / 2.0, cy = (h - 1) / 2.0, mx, my;

	for (unsigned y = 0; y < h; y++)
		for (unsigned x = 0; x < w; x++)
			if (!sample(fx, fy, w, h, cx + (x - cx) / s, cy + (y - cy) / s, &mx, &my) ||
			    srm_encode(mx, my, w, h) == MAP_OUT)
				return 0;
	return 1;
}

static void zoom_apply(uint32_t *srm, const float *fx, const float *fy, unsigned w, unsigned h, double s)
{
	double cx = (w - 1) / 2.0, cy = (h - 1) / 2.0, mx, my;

	for (unsigned y = 0; y < h; y++)
		for (unsigned x = 0; x < w; x++)
			srm[(size_t)y * w + x] = sample(fx, fy, w, h, cx + (x - cx) / s, cy + (y - cy) / s, &mx, &my)
						 ? srm_encode(mx, my, w, h) : MAP_OUT;
}

double align_crop(uint32_t *srm_l, uint32_t *srm_r, unsigned w, unsigned h, double smax)
{
	size_t n = (size_t)w * h;
	float *b = malloc(sizeof(float) * 4 * n);
	float *lx = b, *ly = b + n, *rx = b + 2 * n, *ry = b + 3 * n;
	double lo = 1, hi = smax, s = 0;

	if (!b)
		return 0;
	srm_decode(srm_l, w, n, lx, ly);
	srm_decode(srm_r, w, n, rx, ry);
	if (zoom_ok(lx, ly, w, h, 1) && zoom_ok(rx, ry, w, h, 1)) {
		s = 1;
		goto out;
	}
	if (!zoom_ok(lx, ly, w, h, smax) || !zoom_ok(rx, ry, w, h, smax))
		goto out;
	/* 二分搜尋最小倍率（精度 0.002） */
	while (hi - lo > 0.002) {
		double m = (lo + hi) / 2;

		if (zoom_ok(lx, ly, w, h, m) && zoom_ok(rx, ry, w, h, m))
			hi = m;
		else
			lo = m;
	}
	s = hi;
	zoom_apply(srm_l, lx, ly, w, h, s);
	zoom_apply(srm_r, rx, ry, w, h, s);
out:
	free(b);
	return s;
}
