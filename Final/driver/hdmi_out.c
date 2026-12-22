/*
 * hdmi_out.c - HDMI 顯示：800 × 600 畫面，中間 2 × 2 格（左圖、右圖、硬體視差、濾波後視差），
 *              上方顯示距離與統計
 */
#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include <arm_neon.h>

#include "hdmi_out.h"

#define STRIDE      (HDMI_W * 3)
#define FB_BYTES    ((size_t)STRIDE * HDMI_H)
#define GRID_X      80
#define GRID_Y      104

/* axi_vdma MM2S 暫存器（byte offset） */
#define VDMA_CR     0x00
#define VDMA_SR     0x04
#define VDMA_VSIZE  0x50
#define VDMA_HSIZE  0x54
#define VDMA_STRIDE 0x58
#define VDMA_ADDR1  0x5C

struct rgb { uint8_t r, g, b; };

static const struct rgb BG = { 20, 20, 20 }, FG = { 255, 255, 255 }, DIM = { 170, 170, 170 },
			ACCENT = { 255, 200, 60 };
static uint8_t jet[128][3];       /* 視差 → 色彩（G、B、R 順序），0 = 無效，黑色 */
static unsigned jet_max;          /* 色階上限（視差，-S） */

/* 5 × 7 點陣字型：空白、數字、標點、大寫字母 */
static const char GLYPH_CH[] = " 0123456789.=-%:/()+ABCDEFGHIJKLMNOPQRSTUVWXYZ";
static const uint8_t GLYPH[][7] = {
	{0, 0, 0, 0, 0, 0, 0},
	{0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E}, {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E},
	{0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F}, {0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E},
	{0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02}, {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E},
	{0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E}, {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08},
	{0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E}, {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C},
	{0, 0, 0, 0, 0, 0x0C, 0x0C}, {0, 0, 0x1F, 0, 0x1F, 0, 0}, {0, 0, 0, 0x1F, 0, 0, 0},
	{0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03}, {0, 0x0C, 0x0C, 0, 0x0C, 0x0C, 0},
	{0, 0x01, 0x02, 0x04, 0x08, 0x10, 0}, {0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02},
	{0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08},
	{0, 0x04, 0x04, 0x1F, 0x04, 0x04, 0},
	{0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11}, {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E},
	{0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E}, {0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C},
	{0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F}, {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10},
	{0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F}, {0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11},
	{0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E}, {0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C},
	{0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11}, {0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F},
	{0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11}, {0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11},
	{0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}, {0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10},
	{0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D}, {0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11},
	{0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E}, {0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04},
	{0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E}, {0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04},
	{0x11, 0x11, 0x11, 0x15, 0x15, 0x15, 0x0A}, {0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11},
	{0x11, 0x11, 0x11, 0x0A, 0x04, 0x04, 0x04}, {0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F},
};

static inline void put(uint8_t *fb, int x, int y, struct rgb c)
{
	uint8_t *p;

	if (x < 0 || y < 0 || x >= HDMI_W || y >= HDMI_H)
		return;
	p = fb + (size_t)y * STRIDE + 3 * x;
	p[0] = c.g;
	p[1] = c.b;
	p[2] = c.r;
}

static void fill(uint8_t *fb, int x0, int y0, int w, int h, struct rgb c)
{
	uint8_t *row;

	if (x0 < 0) { w += x0; x0 = 0; }
	if (y0 < 0) { h += y0; y0 = 0; }
	if (x0 + w > HDMI_W) w = HDMI_W - x0;
	if (y0 + h > HDMI_H) h = HDMI_H - y0;
	if (w <= 0 || h <= 0)
		return;
	row = fb + (size_t)y0 * STRIDE + 3 * x0;
	for (int x = 0; x < w; x++)
		put(fb, x0 + x, y0, c);
	for (int y = 1; y < h; y++)
		memcpy(row + (size_t)y * STRIDE, row, 3 * (size_t)w);
}

static void text(uint8_t *fb, int x, int y, int scale, struct rgb c, const char *s)
{
	for (; *s; s++, x += 6 * scale) {
		const char *k = strchr(GLYPH_CH, toupper((unsigned char)*s));
		const uint8_t *g = GLYPH[k ? k - GLYPH_CH : 0];

		for (int r = 0; r < 7; r++)
			for (int b = 0; b < 5; b++)
				if (g[r] & (0x10 >> b))
					fill(fb, x + b * scale, y + r * scale, scale, scale, c);
	}
}

static void rect(uint8_t *fb, int x0, int y0, int w, int h, struct rgb c)
{
	fill(fb, x0, y0, w, 1, c);
	fill(fb, x0, y0 + h - 1, w, 1, c);
	fill(fb, x0, y0, 1, h, c);
	fill(fb, x0 + w - 1, y0, 1, h, c);
}

static void gray_panel(uint8_t *fb, int x0, int y0, const uint8_t *src, unsigned w, unsigned h)
{
	for (unsigned y = 0; y < h; y++) {
		uint8_t *p = fb + (size_t)(y0 + y) * STRIDE + 3 * x0;
		const uint8_t *s = src + (size_t)y * w;
		unsigned x = 0;

		for (; x + 16 <= w; x += 16, p += 48) {
			uint8x16_t g = vld1q_u8(s + x);
			uint8x16x3_t c = { { g, g, g } };

			vst3q_u8(p, c);
		}
		for (; x < w; x++, p += 3)
			p[0] = p[1] = p[2] = s[x];
	}
}

static void disp_panel(uint8_t *fb, int x0, int y0, const uint8_t *d, unsigned w, unsigned h)
{
	for (unsigned y = 0; y < h; y++) {
		uint8_t *p = fb + (size_t)(y0 + y) * STRIDE + 3 * x0;
		const uint8_t *s = d + (size_t)y * w;

		for (unsigned x = 0; x < w; x++, p += 3)
			memcpy(p, jet[s[x] & 127], 3);
	}
}

/* 視差顏色與灰階影像各半混合：形狀看亮度、遠近看顏色。灰階先加 30，暗的物體才看得清楚 */
static void overlay_panel(uint8_t *fb, int x0, int y0, const uint8_t *d, const uint8_t *g, unsigned w, unsigned h)
{
	disp_panel(fb, x0, y0, d, w, h);
	for (unsigned y = 0; y < h; y++) {
		uint8_t *p = fb + (size_t)(y0 + y) * STRIDE + 3 * x0;
		const uint8_t *s = g + (size_t)y * w;

		for (unsigned x = 0; x + 8 <= w; x += 8, p += 24) {
			uint8x8x3_t c = vld3_u8(p);
			uint8x8_t k = vqadd_u8(vld1_u8(s + x), vdup_n_u8(30));

			for (int i = 0; i < 3; i++)
				c.val[i] = vhadd_u8(c.val[i], k);
			vst3_u8(p, c);
		}
	}
}

/* 色階說明：視差 1 ~ jet_max 的顏色條，刻度標視差與距離 Z = f × B / d；黑色 = 無效 */
static void legend_panel(uint8_t *fb, int x0, int y0, unsigned w, unsigned h, double fb_m)
{
	int bx = x0 + 20, by = y0 + 60, bw = (int)w - 40, bh = 28;
	char s[32];

	fill(fb, x0, y0, w, h, BG);
	text(fb, x0 + 20, y0 + 30, 2, FG, "COLOR = DISPARITY");
	for (int i = 0; i < bw; i++) {
		unsigned d = 1 + (unsigned)i * (jet_max - 1) / (bw - 1);
		struct rgb c = { jet[d][2], jet[d][0], jet[d][1] };

		fill(fb, bx + i, by, 1, bh, c);
	}
	for (int k = 0; k <= 4; k++) {
		unsigned d = k ? jet_max * k / 4 : 1;
		int x = bx + (int)((d - 1) * (bw - 1) / (jet_max - 1));

		fill(fb, x, by + bh, 1, 6, FG);
		snprintf(s, sizeof(s), "%u", d);
		text(fb, x - 3 * (int)strlen(s), by + bh + 10, 1, FG, s);
		if (fb_m > 0) {
			snprintf(s, sizeof(s), "%.1fM", fb_m / d);
			text(fb, x - 3 * (int)strlen(s), by + bh + 24, 1, DIM, s);
		}
	}
	text(fb, bx, by + bh + 46, 1, DIM, fb_m > 0 ? "D (PX) / DISTANCE" : "D (PX)");
	fill(fb, bx, by + bh + 70, 20, 14, (struct rgb){ 0, 0, 0 });
	rect(fb, bx, by + bh + 70, 20, 14, DIM);
	text(fb, bx + 28, by + bh + 74, 1, FG, "BLACK = INVALID (UNIQUENESS / LR CHECK)");
}

/*
 * 3 × 3 中值濾波，NEON 一次算 16 個像素。
 * 9 個鄰點各是一個 16 lane 的向量，以奇偶交換排序（odd-even transposition sort，9 輪 36 個比較交換，
 * 每個比較交換 = 一個 vmin + 一個 vmax）排好，每個 lane 各自由小到大。
 * valid_only = 0：取第 5 小（s[4]），邊界照抄輸入。
 * valid_only = 1：0 表示無效。0 會排在最前面，有效值有 n 個時位於 s[9 − n] ~ s[8]，
 *                 中位數為 s[9 − n + n / 2]；n < 3 時輸出 0，邊界輸出 0。
 */
#define CS(a, b) do { uint8x16_t t_ = vminq_u8(a, b); b = vmaxq_u8(a, b); a = t_; } while (0)
/* 奇偶交換排序展開：第 k 輪比較 (i, i + 1)，i 從 k mod 2 開始每次加 2 */
#define SORT9() do { \
	CS(v0, v1); CS(v2, v3); CS(v4, v5); CS(v6, v7); \
	CS(v1, v2); CS(v3, v4); CS(v5, v6); CS(v7, v8); \
	CS(v0, v1); CS(v2, v3); CS(v4, v5); CS(v6, v7); \
	CS(v1, v2); CS(v3, v4); CS(v5, v6); CS(v7, v8); \
	CS(v0, v1); CS(v2, v3); CS(v4, v5); CS(v6, v7); \
	CS(v1, v2); CS(v3, v4); CS(v5, v6); CS(v7, v8); \
	CS(v0, v1); CS(v2, v3); CS(v4, v5); CS(v6, v7); \
	CS(v1, v2); CS(v3, v4); CS(v5, v6); CS(v7, v8); \
	CS(v0, v1); CS(v2, v3); CS(v4, v5); CS(v6, v7); \
} while (0)

static void median3(const uint8_t *in, uint8_t *out, unsigned w, unsigned h, int valid_only)
{
	if (valid_only)
		memset(out, 0, (size_t)w * h);
	else
		memcpy(out, in, (size_t)w * h);
	if (w < 18 || h < 3)
		return;
	for (unsigned y = 1; y + 1 < h; y++)
		for (unsigned x = 1; x + 1 < w; x += 16) {
			unsigned xs = x + 16 < w - 1 ? x : w - 1 - 16;   /* 最後一段往回重疊，結果相同 */
			const uint8_t *a = in + (size_t)(y - 1) * w + xs - 1;
			const uint8_t *b = a + w, *c = a + 2 * (size_t)w;
			uint8x16_t v0 = vld1q_u8(a), v1 = vld1q_u8(a + 1), v2 = vld1q_u8(a + 2);
			uint8x16_t v3 = vld1q_u8(b), v4 = vld1q_u8(b + 1), v5 = vld1q_u8(b + 2);
			uint8x16_t v6 = vld1q_u8(c), v7 = vld1q_u8(c + 1), v8 = vld1q_u8(c + 2), r;

			if (valid_only) {
				/* 非 0 時 vtst = 0xFF = −1：9 個加總是 −n，再取負號得到有效值個數 n */
#define NZ(q) vtstq_u8(q, q)
				uint8x16_t m = vaddq_u8(vaddq_u8(vaddq_u8(NZ(v0), NZ(v1)), vaddq_u8(NZ(v2), NZ(v3))),
							vaddq_u8(vaddq_u8(NZ(v4), NZ(v5)),
								 vaddq_u8(vaddq_u8(NZ(v6), NZ(v7)), NZ(v8))));
				uint8x16_t n = vsubq_u8(vdupq_n_u8(0), m);
#undef NZ

				SORT9();
				r = vandq_u8(v7, vcgeq_u8(n, vdupq_n_u8(3)));
				r = vbslq_u8(vcgeq_u8(n, vdupq_n_u8(5)), v6, r);
				r = vbslq_u8(vcgeq_u8(n, vdupq_n_u8(7)), v5, r);
				r = vbslq_u8(vcgeq_u8(n, vdupq_n_u8(9)), v4, r);
			} else {
				SORT9();
				r = v4;
			}
			vst1q_u8(out + (size_t)y * w + xs, r);
		}
}

static uint8_t clamp255(double v)
{
	return v <= 0 ? 0 : v >= 1 ? 255 : (uint8_t)(v * 255 + 0.5);
}

int hdmi_open(struct hdmi *o, unsigned dmax)
{
	volatile uint32_t *r;

	memset(o, 0, sizeof(*o));
	jet_max = dmax < 127 ? dmax : 127;
	for (int d = 1; d < 128; d++) {            /* jet：遠（d 小）藍、近（d 大）紅 */
		double t = (unsigned)d < dmax ? (double)d / dmax : 1.0;
		double cr = 1.5 - 4 * (t - 0.75 < 0 ? 0.75 - t : t - 0.75);
		double cg = 1.5 - 4 * (t - 0.5 < 0 ? 0.5 - t : t - 0.5);
		double cb = 1.5 - 4 * (t - 0.25 < 0 ? 0.25 - t : t - 0.25);

		jet[d][0] = clamp255(cg);
		jet[d][1] = clamp255(cb);
		jet[d][2] = clamp255(cr);
	}
	o->fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (o->fd < 0) {
		perror("/dev/mem");
		return -1;
	}
	o->vdma = mmap(NULL, 0x10000, PROT_READ | PROT_WRITE, MAP_SHARED, o->fd, HDMI_VDMA);
	o->fb = mmap(NULL, FB_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, o->fd, HDMI_FB_PHYS);
	o->shadow = malloc(FB_BYTES);
	if (o->vdma == MAP_FAILED || o->fb == MAP_FAILED || !o->shadow) {
		perror("hdmi mmap");
		return -1;
	}
	fill(o->shadow, 0, 0, HDMI_W, HDMI_H, BG);
	memcpy(o->fb, o->shadow, FB_BYTES);

	r = o->vdma;
	r[VDMA_CR / 4] = 4;                         /* 重置 */
	for (int i = 0; i < 1000 && (r[VDMA_CR / 4] & 4); i++)
		usleep(100);
	r[VDMA_CR / 4] = 0x3;                       /* RS + circular（一個 frame buffer 反覆讀） */
	r[VDMA_ADDR1 / 4] = HDMI_FB_PHYS;
	r[VDMA_STRIDE / 4] = STRIDE;
	r[VDMA_HSIZE / 4] = STRIDE;
	r[VDMA_VSIZE / 4] = HDMI_H;                 /* 寫入 VSIZE 後開始傳輸 */
	usleep(50000);
	printf("hdmi: %ux%u, VDMA CR 0x%08x SR 0x%08x%s\n", HDMI_W, HDMI_H, r[VDMA_CR / 4], r[VDMA_SR / 4],
	       (r[VDMA_SR / 4] & 0x71) ? "  (halted or error)" : "");
	return 0;
}

void hdmi_draw(struct hdmi *o, const struct hdmi_view *v)
{
	static uint8_t *med, *dc;
	uint8_t *fb = o->shadow;
	unsigned w = v->w, h = v->h;
	int x1 = GRID_X + w, y1 = GRID_Y + h;
	int rx = (w - v->roi_w) / 2, ry = (h - v->roi_h) / 2;
	char s[96];

	if (w > 320 || h > 240)
		return;
	if (!med) {
		med = malloc((size_t)w * h);
		dc = malloc((size_t)w * h);
	}
	memcpy(dc, v->disp, (size_t)w * h);       /* 視差在不經 cache 的 DMA 緩衝區，先整塊複製出來 */

	fill(fb, 0, 0, HDMI_W, GRID_Y - 4, BG);
	text(fb, GRID_X, 10, 2, DIM, "STEREO DEPTH  ZYBO Z7-20  CENSUS 5X5  D=128");
	if (v->z_m > 0)
		snprintf(s, sizeof(s), "Z %.2f M", v->z_m);
	else
		snprintf(s, sizeof(s), "Z --");
	text(fb, GRID_X, 38, 6, ACCENT, s);
	if (v->hw_lr)
		snprintf(s, sizeof(s), "D %.1f PX  IN %.0f%%  VALID %.0f%%", v->d_px, 100 * v->inlier,
			 100 * v->lr_keep);
	else if (v->checked)
		snprintf(s, sizeof(s), "D %.1f PX  IN %.0f%%  LR %.0f%%", v->d_px, 100 * v->inlier,
			 100 * v->lr_keep);
	else
		snprintf(s, sizeof(s), "D %.1f PX  IN %.0f%%", v->d_px, 100 * v->inlier);
	text(fb, 440, 40, 2, FG, s);
	snprintf(s, sizeof(s), "%.1f FPS  HW %.2f MS", v->fps, v->hw_ms);
	text(fb, 440, 64, 2, FG, s);
	if (v->align) {
		/* 寬度上限約 30 字（x = 440 ~ 800） */
		if (v->align > 0)
			snprintf(s, sizeof(s), "ALIGN %.1f>%.1f PX ZOOM %.2f", v->align_px, v->align_res, v->align_zoom);
		else
			snprintf(s, sizeof(s), "ALIGN OK %.1f PX ZOOM %.2f", v->align_px, v->align_zoom);
		text(fb, 440, 84, 2, DIM, s);
	}

	gray_panel(fb, GRID_X, GRID_Y, v->left, w, h);
	if (v->refined)
		overlay_panel(fb, x1, GRID_Y, v->refined, v->left, w, h);
	else
		gray_panel(fb, x1, GRID_Y, v->right, w, h);
	disp_panel(fb, GRID_X, y1, dc, w, h);
	if (v->refined) {
		/* 已處理完 */
	} else if (v->checked || v->hw_lr) {
		/* 一致性檢查後的視差原樣顯示，無效（0）為黑色，不補洞 */
	} else {
		median3(dc, med, w, h, 0);
	}
	if (v->hw_lr)
		legend_panel(fb, x1, y1, w, h, v->fb_m);
	else
		disp_panel(fb, x1, y1, v->refined ? v->refined : v->checked ? v->checked : med, w, h);
	rect(fb, GRID_X + rx, GRID_Y + ry, v->roi_w, v->roi_h, ACCENT);
	rect(fb, GRID_X + rx, y1 + ry, v->roi_w, v->roi_h, FG);
	if (!v->hw_lr)
		rect(fb, x1 + rx, y1 + ry, v->roi_w, v->roi_h, FG);

	fill(fb, GRID_X, GRID_Y, 6 * 4 + 4, 11, BG);
	text(fb, GRID_X + 2, GRID_Y + 2, 1, FG, "LEFT");
	fill(fb, x1, GRID_Y, 6 * (v->refined ? 16 : 5) + 4, 11, BG);
	text(fb, x1 + 2, GRID_Y + 2, 1, FG, v->refined ? "DEPTH ON CAMERA" : "RIGHT");
	if (v->hw_lr) {
		fill(fb, GRID_X, y1, 6 * 32 + 4, 11, BG);
		text(fb, GRID_X + 2, y1 + 2, 1, FG, "DISPARITY FPGA (UNIQUENESS + LR)");
	} else {
		fill(fb, GRID_X, y1, 6 * 15 + 4, 11, BG);
		text(fb, GRID_X + 2, y1 + 2, 1, FG, "DISPARITY FPGA");
	}
	if (v->hw_lr) {
		/* 色階說明，沒有標題列 */
	} else if (v->refined) {
		fill(fb, x1, y1, 6 * 22 + 4, 11, BG);
		text(fb, x1 + 2, y1 + 2, 1, FG, "LR + TEMPORAL + EDGE");
	} else if (v->checked) {
		fill(fb, x1, y1, 6 * 8 + 4, 11, BG);
		text(fb, x1 + 2, y1 + 2, 1, FG, "LR CHECK");
	} else {
		fill(fb, x1, y1, 6 * 10 + 4, 11, BG);
		text(fb, x1 + 2, y1 + 2, 1, FG, "MEDIAN 3X3");
	}

	memcpy(o->fb, fb, FB_BYTES);
}

void hdmi_close(struct hdmi *o)
{
	if (o->vdma && o->vdma != MAP_FAILED)
		o->vdma[VDMA_CR / 4] = 0;           /* 停止 VDMA */
	if (o->vdma && o->vdma != MAP_FAILED)
		munmap((void *)o->vdma, 0x10000);
	if (o->fb && o->fb != MAP_FAILED)
		munmap(o->fb, FB_BYTES);
	free(o->shadow);
	if (o->fd > 0)
		close(o->fd);
}
