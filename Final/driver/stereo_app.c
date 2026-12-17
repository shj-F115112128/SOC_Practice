/*
 * stereo_app.c - 使用 /dev/stereo 計算視差圖
 *
 *   stereo_app info
 *   stereo_app run L R OUT [-w W -h H] [-e EXP] [-n RUNS] [-s] [-A] [-D N]
 *
 *   L、R    左右圖，8-bit 灰階：.pgm（P5，寬高從檔頭讀）或 raw .bin（需 -w -h）
 *   OUT     視差圖，副檔名 .pgm 寫 P5 檔頭，其他寫 raw
 *   -e EXP  golden 視差圖（raw 或 .pgm），逐像素比較
 *   -n RUNS 硬體執行次數（預設 1），每次都印 PPA 計數器
 *   -s      同時在 ARM 上以軟體算一次（與硬體相同演算法），比較結果與時間（不含代價聚合）
 *   -A      開啟代價聚合（golden 用 stereo_golden.py bin --aggr 產生）
 *   -D N    搜尋上限，只比較 d <= N（golden 用 --dlim N 產生）
 *
 * 流程：mmap 三塊 DMA 緩衝區 → 左右圖複製進去 → ioctl(RUN)（driver 啟動硬體並睡著等中斷）
 *       → 從視差緩衝區複製出來 → 存檔 / 比較
 * 結束時印 "RESULT PASS" 或 "RESULT FAIL"（有 -e 或 -s 才判定）。
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <sys/mman.h>
#include "stereo.h"
#include "stereo_agg.h"

#define DEV_PATH "/dev/stereo"

static void usage(void)
{
	fprintf(stderr,
		"usage: stereo_app info\n"
		"       stereo_app run L R OUT [-w W -h H] [-e EXP] [-n RUNS] [-s] [-A] [-D N]\n");
	exit(2);
}

static double now_us(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

static int ends_with(const char *s, const char *suf)
{
	size_t a = strlen(s), b = strlen(suf);
	return a >= b && strcmp(s + a - b, suf) == 0;
}

/* 讀 8-bit 灰階影像；.pgm 由檔頭給寬高，raw 需事先給 *w、*h */
static uint8_t *load_gray(const char *path, unsigned *w, unsigned *h)
{
	FILE *f = fopen(path, "rb");
	uint8_t *p;
	size_t n;

	if (!f) {
		perror(path);
		return NULL;
	}
	if (ends_with(path, ".pgm")) {
		unsigned pw, ph, maxv;
		if (fscanf(f, "P5 %u %u %u", &pw, &ph, &maxv) != 3 || maxv != 255 || fgetc(f) == EOF) {
			fprintf(stderr, "%s: not an 8-bit P5 PGM\n", path);
			fclose(f);
			return NULL;
		}
		if ((*w && *w != pw) || (*h && *h != ph)) {
			fprintf(stderr, "%s: size %ux%u differs from %ux%u\n", path, pw, ph, *w, *h);
			fclose(f);
			return NULL;
		}
		*w = pw;
		*h = ph;
	} else if (!*w || !*h) {
		fprintf(stderr, "%s: raw file needs -w and -h\n", path);
		fclose(f);
		return NULL;
	}
	n = (size_t)*w * *h;
	p = malloc(n);
	if (!p || fread(p, 1, n, f) != n) {
		fprintf(stderr, "%s: short file (need %zu bytes)\n", path, n);
		free(p);
		fclose(f);
		return NULL;
	}
	fclose(f);
	return p;
}

static int save_gray(const char *path, const uint8_t *p, unsigned w, unsigned h)
{
	FILE *f = fopen(path, "wb");
	if (!f) {
		perror(path);
		return -1;
	}
	if (ends_with(path, ".pgm"))
		fprintf(f, "P5\n%u %u\n255\n", w, h);
	fwrite(p, 1, (size_t)w * h, f);
	fclose(f);
	return 0;
}

/* ---------- ARM 軟體版（與 model/stereo_golden.py、硬體相同的定義） ---------- */

/* 5x5 census：鄰居 < 中心記 1，(-2,-2) 為 bit 23、(+2,+2) 為 bit 0；只有 2 <= x <= W-3、2 <= y <= H-3 有效 */
static void census(const uint8_t *img, uint32_t *out, unsigned w, unsigned h)
{
	unsigned x, y;
	int dy, dx;

	memset(out, 0, sizeof(uint32_t) * w * h);
	for (y = 2; y + 2 < h; y++)
		for (x = 2; x + 2 < w; x++) {
			uint8_t c = img[y * w + x];
			uint32_t acc = 0;
			for (dy = -2; dy <= 2; dy++)
				for (dx = -2; dx <= 2; dx++) {
					if (!dy && !dx)
						continue;
					acc = (acc << 1) | (img[(y + dy) * w + x + dx] < c);
				}
			out[y * w + x] = acc;
		}
}

/* cost = popcount(CL xor CR(x-d))，x-d < 2 時為 31；WTA 取最小 cost，同分取最小 d；邊界輸出 0 */
static void stereo_sw(const uint8_t *l, const uint8_t *r, uint8_t *disp,
		      unsigned w, unsigned h, unsigned dmax)
{
	uint32_t *cl = malloc(sizeof(uint32_t) * w * h);
	uint32_t *cr = malloc(sizeof(uint32_t) * w * h);
	unsigned x, y, d;

	census(l, cl, w, h);
	census(r, cr, w, h);
	memset(disp, 0, (size_t)w * h);
	for (y = 2; y + 2 < h; y++)
		for (x = 2; x + 2 < w; x++) {
			uint32_t c = cl[y * w + x];
			unsigned best = 31, bd = 0;
			for (d = 0; d < dmax && x >= d + 2; d++) {
				unsigned cost = __builtin_popcount(c ^ cr[y * w + x - d]);
				if (cost < best) {
					best = cost;
					bd = d;
				}
			}
			/* 所有 d 都無效（只會在 x-d < 2 全成立時）→ 全是 31，取 d = 0，與硬體一致 */
			disp[y * w + x] = (uint8_t)bd;
		}
	free(cl);
	free(cr);
}

static unsigned compare(const char *tag, const uint8_t *got, const uint8_t *exp, unsigned w, unsigned h)
{
	unsigned i, bad = 0, n = w * h;

	for (i = 0; i < n; i++)
		if (got[i] != exp[i]) {
			if (bad < 8)
				printf("  %s mismatch (x=%u, y=%u) got %u exp %u\n",
				       tag, i % w, i / w, got[i], exp[i]);
			bad++;
		}
	printf("  %s: %u / %u pixels differ\n", tag, bad, n);
	return bad;
}

/* ---------- 指令 ---------- */

static int cmd_info(int fd)
{
	struct stereo_info info;
	int i;

	if (ioctl(fd, STEREO_IOC_INFO, &info) < 0) {
		perror("STEREO_IOC_INFO");
		return 1;
	}
	printf("D %u, MAX_W %u, aclk %u Hz\n", info.dmax, info.max_w, info.aclk_hz);
	for (i = 0; i < STEREO_NUM_BUF; i++)
		printf("buf %d (%s): phys 0x%08x, %u bytes\n", i,
		       i == 0 ? "left" : i == 1 ? "right" : "disparity", info.phys[i], info.buf_size);
	return 0;
}

static int cmd_run(int fd, int argc, char **argv)
{
	const char *lp, *rp, *op, *ep = NULL;
	unsigned w = 0, h = 0, runs = 1, n, k, pad;
	unsigned dlim = 0, win;
	int sw = 0, agg = 0, fail = 0, i;
	uint8_t *l, *r, *exp = NULL, *out, *ref = NULL, *buf;
	struct stereo_info info;

	if (argc < 3)
		usage();
	lp = argv[0];
	rp = argv[1];
	op = argv[2];
	for (i = 3; i < argc; i++) {
		if (!strcmp(argv[i], "-w") && i + 1 < argc)
			w = strtoul(argv[++i], NULL, 0);
		else if (!strcmp(argv[i], "-h") && i + 1 < argc)
			h = strtoul(argv[++i], NULL, 0);
		else if (!strcmp(argv[i], "-e") && i + 1 < argc)
			ep = argv[++i];
		else if (!strcmp(argv[i], "-n") && i + 1 < argc)
			runs = strtoul(argv[++i], NULL, 0);
		else if (!strcmp(argv[i], "-s"))
			sw = 1;
		else if (!strcmp(argv[i], "-A"))
			agg = 1;
		else if (!strcmp(argv[i], "-D") && i + 1 < argc)
			dlim = strtoul(argv[++i], NULL, 0);
		else
			usage();
	}

	l = load_gray(lp, &w, &h);
	if (!l)
		return 1;
	r = load_gray(rp, &w, &h);
	if (!r)
		return 1;
	if (ep && !(exp = load_gray(ep, &w, &h)))
		return 1;
	n = w * h;

	if (ioctl(fd, STEREO_IOC_INFO, &info) < 0) {
		perror("STEREO_IOC_INFO");
		return 1;
	}
	if (n > info.buf_size) {
		fprintf(stderr, "image %ux%u larger than buffer %u\n", w, h, info.buf_size);
		return 1;
	}
	buf = mmap(NULL, (size_t)info.buf_size * STEREO_NUM_BUF, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (buf == MAP_FAILED) {
		perror("mmap");
		return 1;
	}
	out = malloc(n);
	pad = info.buf_size - n < 64 ? info.buf_size - n : 64;   /* 視差圖之後留來檢查越界寫入的 byte */
	if (stereo_set_agg(fd, agg, dlim, w, &win) < 0)
		return 1;
	printf("image %ux%u, D %u, aclk %u Hz, aggregation %ux%u, search limit %u (0 = none)\n",
	       w, h, info.dmax, info.aclk_hz, win, win, dlim);

	memcpy(buf, l, n);
	memcpy(buf + info.buf_size, r, n);

	for (k = 1; k <= runs; k++) {
		struct stereo_run run;
		double t0, t1;
		int ret;

		memset(buf + 2 * info.buf_size, 0xA5, n + pad);  /* 沒寫到的像素會保持 0xA5 */
		memset(&run, 0, sizeof(run));
		run.width = w;
		run.height = h;
		t0 = now_us();
		ret = ioctl(fd, STEREO_IOC_RUN, &run);
		t1 = now_us();
		if (ret < 0 && errno != ETIMEDOUT) {
			perror("STEREO_IOC_RUN");
			return 1;
		}
		printf("run %u: %s INT 0x%x STATUS 0x%02x\n", k, ret < 0 ? "TIMEOUT" : "ok",
		       run.int_status, run.status);
		printf("  CYCLES %u (%.3f clk/px, %.3f ms at aclk)  RD_BURSTS %u  WR_BURSTS %u  IN_WAIT %u  OUT_BLOCKED %u\n",
		       run.cycles, (double)run.cycles / n,
		       info.aclk_hz ? run.cycles * 1e3 / info.aclk_hz : 0.0,
		       run.rd_bursts, run.wr_bursts, run.in_wait, run.out_blocked);
		printf("  start -> irq %u us, ioctl %.0f us\n", run.wall_us, t1 - t0);
		if (ret < 0 || run.int_status != STEREO_INT_DONE ||
		    (run.status & (STEREO_ST_SYNC_ERR | STEREO_ST_AXI_ERR | STEREO_ST_CFG_ERR)))
			fail = 1;

		memcpy(out, buf + 2 * info.buf_size, n);
		for (i = 0; i < (int)pad && i < 8; i++)        /* 影像之後的 byte 不應被寫到 */
			if (buf[2 * info.buf_size + n + i] != 0xA5) {
				printf("  overwrite past end at +%d\n", i);
				fail = 1;
			}
		if (exp && compare("hw vs golden", out, exp, w, h))
			fail = 1;
	}

	if (sw && (agg || dlim)) {
		printf("ARM software has no aggregation / search limit: -s skipped\n");
		sw = 0;
	}
	if (sw) {
		double t0, t1;
		ref = malloc(n);
		t0 = now_us();
		stereo_sw(l, r, ref, w, h, info.dmax);
		t1 = now_us();
		printf("ARM software: %.1f ms\n", (t1 - t0) / 1e3);
		if (compare("hw vs ARM", out, ref, w, h))
			fail = 1;
	}

	save_gray(op, out, w, h);
	printf("saved %s\n", op);
	if (exp || sw)
		printf("RESULT %s\n", fail ? "FAIL" : "PASS");
	munmap(buf, (size_t)info.buf_size * STEREO_NUM_BUF);
	return fail;
}

int main(int argc, char **argv)
{
	int fd, ret;

	if (argc < 2)
		usage();
	fd = open(DEV_PATH, O_RDWR);
	if (fd < 0) {
		perror(DEV_PATH);
		return 1;
	}
	if (!strcmp(argv[1], "info"))
		ret = cmd_info(fd);
	else if (!strcmp(argv[1], "run"))
		ret = cmd_run(fd, argc - 2, argv + 2);
	else
		usage();
	close(fd);
	return ret;
}
