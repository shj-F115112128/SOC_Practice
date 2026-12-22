/*
 * stereo_cam.c - 雙 UVC 攝影機即時深度估測
 *
 * 每一對影像：
 *   1. 兩顆攝影機各自 DQBUF，依時間戳配對（相差 ≤ 半個 frame 才算同一對，否則丟掉較舊的那張）
 *   2. YUYV 取 Y 成灰階；有校正查表（-m）時同時做校正（rectification，SRM2 雙線性內插、SRM1 最近鄰）
 *      bitstream 含校正硬體（stereo_ip RECT 暫存器）且查表為 SRM2 時，校正改由 FPGA 做：
 *      ARM 只取 Y，未校正灰階放在 DMA 緩衝區後段，stereo_ip 先校正再算視差（-R 強制用 ARM 校正）
 *   3. 左右灰階複製進 /dev/stereo 的 DMA 緩衝區，STEREO_IOC_RUN 由 stereo_ip 計算視差圖
 *   3a.（-C）左右一致性檢查：左右影像各自水平翻轉後對調再算一次，得到以右圖為基準的視差 D_R；
 *        左圖像素 x 的視差 d 若 |D_R(x − d) − d| > 1（被遮擋或匹配錯誤）就設為 0（無效）
 *   4. 取畫面中央區域（ROI）視差直方圖的峰值 d（小數），換算距離 Z = f × B / d
 * 每秒印一次：配對 fps、掉格與丟棄張數、左右時間差、各步驟時間、ROI 視差與距離。
 *
 * 用法：
 *   stereo_cam [-l /dev/video0] [-r /dev/video1] [-w 320] [-h 240] [-f 30] [-n 對數，0 = 直到 Ctrl-C]
 *              [-m rect.bin] [-F f（像素）] [-B 基線（m）] [-c ROI寬,ROI高]
 *              [-o 資料夾 -s 每幾對存一次 PGM] [-N]（不跑硬體，只擷取左右影像，拍校正照片用）
 *              [-L bcdDevice]（依 USB 韌體版本找左相機，另一台當右相機；Hub 插孔對調也不影響）
 *              [-H]（HDMI 輸出：左右圖、視差圖與距離，需含 HDMI 的 bitstream，見 hdmi_out.h）
 *              [-C]（左右一致性檢查，stereo_ip 每對多算一次；ROI 距離只用通過檢查的像素）
 *              [-A]（stereo_ip 開啟代價聚合，寬度不可超過 AGG_W，見 stereo_agg.h）
 *              [-T 電腦IP:port]（以 TCP 把左右圖、視差圖與距離傳到電腦，電腦端執行 stereo_view.py 顯示）
 *              [-R]（校正用 ARM 軟體做，不用 FPGA）[-V]（FPGA 校正時每對都和 ARM 軟體校正逐像素比對）
 *              [-U 唯一性比例 /64] [-X 低紋理門檻]（stereo_ip 把不可信的視差設為 0，見 stereo_agg.h）
 *              -C 時 bitstream 支援就由 stereo_ip 做左右一致性檢查（每對一次）；[-Q] 強制改用 ARM（跑兩次）
 *
 * 校正查表檔（little-endian），由 PC 端校正程式 calib/stereo_calib.py 產生：
 *   char  magic[4] = "SRM2"（雙線性）或 "SRM1"（最近鄰，舊格式）
 *   u32   width, height
 *   f32   f（校正後焦距，像素）、B（基線，m）
 *   u32   mapL[width × height]、mapR[width × height]；0xFFFFFFFF 表示落在原始影像外，填 0
 *         SRM1：校正後像素 i 取原始影像的第 sy × width + sx 個像素
 *         SRM2：bit 0~23 為左上角鄰點序號 y0 × width + x0，bit 24~27 / 28~31 為 x、y 小數 × 16；
 *               I = [(a(16 − fx) + b·fx)(16 − fy) + (c(16 − fx) + d·fx)fy + 128] / 256，
 *               a、b、c、d 為 (x0, y0)、(x0 + 1, y0)、(x0, y0 + 1)、(x0 + 1, y0 + 1)
 */
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "stereo.h"
#include "v4l2_cam.h"
#include "hdmi_out.h"
#include "refine.h"
#include "net_view.h"
#include "stereo_agg.h"
#include "stereo_rect.h"
#include "autoalign.h"

#define DEV_STEREO  "/dev/" STEREO_DEV_NAME
#define MAP_NONE    0xFFFFFFFFu
#define DMAX        128

static volatile sig_atomic_t stop;

static void on_sigint(int sig)
{
	(void)sig;
	stop = 1;
}

struct side {
	const char *dev;
	struct v4l2_cam cam;
	struct cam_frame f;
	int have;                  /* f 是一張尚未還給 driver 的影像 */
	uint32_t *map;             /* 校正查表，序號已換成 YUYV 緩衝區內的 byte offset；NULL = 不校正 */
	int bilinear;              /* map 為 SRM2：bit 24~31 是內插權重 */
	uint8_t *gray;
	uint8_t *vgray;            /* -V：ARM 軟體校正結果，和 FPGA 比對 */
	uint64_t *hwmap;           /* 硬體格式的查表（SRM2 才有） */
	uint32_t *srm;             /* 檔案中的原始查表（原圖序號；-G 自動對齊時修改後重建 map、hwmap） */
	unsigned span;             /* 硬體查表需要的原圖列數 */
	unsigned long skipped;     /* 配對不到而丟掉的張數 */
};

static int save_pgm(const char *path, const uint8_t *p, unsigned w, unsigned h, unsigned maxval)
{
	FILE *f = fopen(path, "wb");

	if (!f) {
		perror(path);
		return -1;
	}
	fprintf(f, "P5\n%u %u\n%u\n", w, h, maxval);
	fwrite(p, 1, (size_t)w * h, f);
	fclose(f);
	return 0;
}

/* 讀校正查表；f、B 寫回 *fpx、*base（命令列 -F、-B 優先） */
/* srm（原圖序號）→ 硬體查表 hwmap 與 ARM 用的 map（YUYV 緩衝區 byte offset） */
static int map_prepare(struct side *s, unsigned w, unsigned h, const char *path)
{
	size_t i, n = (size_t)w * h;

	/* 硬體查表要用原圖序號 */
	if (s->bilinear && w % 2 == 0) {
		if (!s->hwmap)
			s->hwmap = malloc(rect_map_words(w, h) * sizeof(uint64_t));
		if (s->hwmap)
			s->span = rect_build_map(s->srm, w, h, s->hwmap);
	}
	/* 原始像素序號 → YUYV 緩衝區內 Y 的 byte offset（SRM2 保留 bit 24~31 的權重） */
	for (i = 0; i < n; i++) {
		uint32_t m = s->srm[i], idx = s->bilinear ? m & 0xFFFFFF : m, off;

		s->map[i] = m;
		if (m == MAP_NONE)
			continue;
		/* SRM2 的四個鄰點都要在影像內：x0 ≤ w − 2、y0 ≤ h − 2 */
		if (idx >= n || (s->bilinear && (idx % w > w - 2 || idx / w > h - 2))) {
			fprintf(stderr, "%s: entry %zu out of range\n", path, i);
			return -1;
		}
		off = (idx / w) * s->cam.stride + 2 * (idx % w);
		if (off > 0xFFFFFF) {
			fprintf(stderr, "%s: image too large for SRM2\n", path);
			return -1;
		}
		s->map[i] = s->bilinear ? off | (m & 0xFF000000u) : off;
	}
	return 0;
}

static int load_rect(const char *path, unsigned w, unsigned h, struct side *L, struct side *R,
		     float *fpx, float *base)
{
	FILE *fp = fopen(path, "rb");
	char magic[4];
	uint32_t hw[2];
	float fb[2];
	size_t n = (size_t)w * h;
	struct side *s[2] = { L, R };
	int k, ret = -1;

	if (!fp) {
		perror(path);
		return -1;
	}
	if (fread(magic, 1, 4, fp) != 4 || (memcmp(magic, "SRM1", 4) && memcmp(magic, "SRM2", 4)) ||
	    fread(hw, 4, 2, fp) != 2 || fread(fb, 4, 2, fp) != 2) {
		fprintf(stderr, "%s: not a rectification map (SRM1 / SRM2)\n", path);
		goto out;
	}
	L->bilinear = R->bilinear = magic[3] == '2';
	if (hw[0] != w || hw[1] != h) {
		fprintf(stderr, "%s: map is %ux%u, camera is %ux%u\n", path, hw[0], hw[1], w, h);
		goto out;
	}
	if (*fpx <= 0)
		*fpx = fb[0];
	if (*base <= 0)
		*base = fb[1];

	for (k = 0; k < 2; k++) {
		s[k]->srm = malloc(n * sizeof(uint32_t));
		s[k]->map = malloc(n * sizeof(uint32_t));
		if (!s[k]->srm || !s[k]->map || fread(s[k]->srm, 4, n, fp) != n) {
			fprintf(stderr, "%s: short file\n", path);
			goto out;
		}
		if (map_prepare(s[k], w, h, path) < 0)
			goto out;
	}
	ret = 0;
out:
	fclose(fp);
	return ret;
}

/* YUYV → 灰階（dst），use_map = 1 且有查表時同時校正 */
static void to_gray(struct side *s, uint8_t *dst, int use_map, unsigned w, unsigned h)
{
	const uint8_t *src = s->f.yuyv;
	size_t i, n = (size_t)w * h, st = s->cam.stride;

	if (!s->map || !use_map) {
		yuyv_to_gray(src, s->cam.stride, dst, w, h);
		return;
	}
	if (s->bilinear) {
		/* YUYV 中相鄰像素的 Y 相差 2 byte，下一列相差 stride */
		for (i = 0; i < n; i++) {
			uint32_t m = s->map[i];
			const uint8_t *p;
			unsigned fx, fy, top, bot;

			if (m == MAP_NONE) {
				dst[i] = 0;
				continue;
			}
			p = src + (m & 0xFFFFFF);
			fx = (m >> 24) & 15;
			fy = m >> 28;
			top = p[0] * (16 - fx) + p[2] * fx;
			bot = p[st] * (16 - fx) + p[st + 2] * fx;
			dst[i] = (top * (16 - fy) + bot * fy + 128) >> 8;
		}
		return;
	}
	for (i = 0; i < n; i++) {
		uint32_t m = s->map[i];

		dst[i] = m == MAP_NONE ? 0 : src[m];
	}
}

struct gray_job {
	struct side *s;
	int hw_rect, verify;
	unsigned w, h;
};

/* FPGA 校正時只取 Y（-V 另外用 ARM 校正一份來比對），否則 ARM 取 Y 同時校正 */
static void gray_job_run(struct gray_job *j)
{
	to_gray(j->s, j->s->gray, !j->hw_rect, j->w, j->h);
	if (j->hw_rect && j->verify)
		to_gray(j->s, j->s->vgray, 1, j->w, j->h);
}

static void *gray_thread(void *arg)
{
	gray_job_run(arg);
	return NULL;
}

/* -V：FPGA 與 ARM 校正結果不同的像素數 */
static unsigned long count_diff(const uint8_t *a, const uint8_t *b, size_t n)
{
	unsigned long d = 0;

	for (size_t i = 0; i < n; i++)
		d += a[i] != b[i];
	return d;
}

static int grab(struct side *s)
{
	int r;

	if (s->have)
		return 0;
	r = cam_grab(&s->cam, &s->f, 2000);
	if (r == 0)
		s->have = 1;
	else if (r > 0 && !stop)
		fprintf(stderr, "%s: no frame for 2 s\n", s->dev);
	return r;
}

static void release(struct side *s)
{
	if (s->have) {
		cam_release(&s->cam, &s->f);
		s->have = 0;
	}
}

/*
 * -G：開機自動對齊（說明見 autoalign.h）。取 npairs 對影像，以目前查表在 ARM 上校正，
 * 量測左右同一特徵點的列差並擬合 dy = a·x + b·y + c，修正右圖查表。
 * 回傳 1 = 已修正、0 = 不需修正或特徵點不足（保留原查表）、-1 = 錯誤
 */
static int auto_align(struct side *L, struct side *R, unsigned w, unsigned h, unsigned dmax,
		      unsigned npairs, const char *path, double *before, double *after, double *zoom)
{
	struct align_pts *p = calloc(1, sizeof(*p));
	double c[3], half = 500000.0 / 30, mb = 0, ma = 0;

	*zoom = 1;
	unsigned got = 0, tries = 0;
	int inl, ret = 0;

	if (!p)
		return -1;
	while (got < npairs && tries++ < 20 * npairs && !stop) {
		double dt;

		if (grab(L) < 0 || grab(R) < 0) {
			ret = -1;
			goto out;
		}
		dt = L->f.t_us - R->f.t_us;
		if (dt > half) {
			release(R);
			continue;
		}
		if (dt < -half) {
			release(L);
			continue;
		}
		/* 前幾張曝光還沒穩定，略過；之後每 5 對取一對（場景有人走動時取不同畫面） */
		if (tries > 10 && tries % 5 == 0) {
			to_gray(L, L->gray, 1, w, h);
			to_gray(R, R->gray, 1, w, h);
			align_collect(p, L->gray, R->gray, w, h, dmax);
			got++;
		}
		release(L);
		release(R);
	}
	inl = align_fit(p, c, &mb, &ma);
	*before = mb;
	*after = ma;
	if (inl < 0) {
		printf("auto-align: only %u feature points, keeping %s (point the cameras at a textured scene)\n",
		       p->n, path);
		goto out;
	}
	printf("auto-align: %u pairs, %u points, %d inliers; row error before %.2f px\n", got, p->n, inl, mb);
	printf("auto-align: dy = %+.5f x %+.5f y %+.2f (rotation %+.2f deg, vertical scale %+.2f %%), "
	       "residual %.2f px\n", c[0], c[1], c[2], atan(c[0]) * 180 / M_PI, c[1] * 100, ma);
	if (mb < 0.25) {
		printf("auto-align: already aligned, keeping the row alignment of %s\n", path);
	} else {
		align_apply(R->srm, w, h, c);
		ret = 1;
	}
out:
	/* 裁掉黑邊（相機視野外的區域）：兩張圖以中心同倍率放大，焦距隨之放大 */
	*zoom = align_crop(L->srm, R->srm, w, h, 1.3);
	if (*zoom > 1)
		printf("auto-align: zoom x%.3f to remove the black borders\n", *zoom);
	else if (*zoom <= 0)
		printf("auto-align: black borders need more than x1.3 zoom, kept\n");
	if (ret >= 0 && (map_prepare(L, w, h, "auto-align") < 0 || map_prepare(R, w, h, "auto-align") < 0))
		ret = -1;
	free(p);
	return ret;
}

/*
 * ROI 內的視差估計：直方圖峰值。
 * 沒有代價聚合時，部分像素匹配錯誤，錯誤值散布在 0 ~ D - 1，會把中位數拉向中間；
 * 正確值則集中在真實視差附近。取相鄰 3 格加總最大的位置為峰值 p，
 * 再對 p ± 2 內的像素做加權平均，得到小數視差。d = 0（邊界、無效）不計。
 * 回傳 p ± 2 內像素佔 ROI 有效像素的比例（inlier），*dest = 0 表示 ROI 內沒有有效像素。
 */
static double roi_peak(const uint8_t *D, unsigned w, unsigned h, unsigned rw, unsigned rh,
		       double *dest)
{
	unsigned long hist[DMAX + 2] = { 0 }, cnt = 0, best = 0, sum = 0, wsum = 0;
	unsigned x0 = (w - rw) / 2, y0 = (h - rh) / 2, x, y, d, p = 0, lo, hi;

	for (y = y0; y < y0 + rh; y++)
		for (x = x0; x < x0 + rw; x++) {
			d = D[(size_t)y * w + x];
			if (d && d < DMAX) {
				hist[d]++;
				cnt++;
			}
		}
	*dest = 0;
	if (!cnt)
		return 0;
	for (d = 1; d < DMAX; d++) {
		unsigned long s3 = hist[d - 1] + hist[d] + hist[d + 1];

		if (s3 > best) {
			best = s3;
			p = d;
		}
	}
	lo = p > 3 ? p - 2 : 1;
	hi = p + 2 < DMAX ? p + 2 : DMAX - 1;
	for (d = lo; d <= hi; d++) {
		sum += hist[d];
		wsum += hist[d] * d;
	}
	*dest = (double)wsum / sum;
	return (double)sum / cnt;
}

/* 每列左右翻轉 */
static void flip_rows(const uint8_t *in, uint8_t *out, unsigned w, unsigned h)
{
	for (unsigned y = 0; y < h; y++) {
		const uint8_t *s = in + (size_t)y * w;
		uint8_t *d = out + (size_t)y * w + w - 1;

		for (unsigned x = 0; x < w; x++)
			*d-- = s[x];
	}
}

/*
 * 左右一致性檢查。Dl：以左圖為基準的視差；Drf：左右影像翻轉後對調算出的視差，
 * 第 y 列第 w − 1 − xr 個值就是右圖像素 xr 的視差 D_R(xr)。
 * Dl(x) = d 時對應右圖 xr = x − d，|D_R(xr) − d| ≤ 1 才保留，否則寫 0。回傳保留比例（只算 d > 0）。
 */
/* 內部像素中視差 > 0 的比例 */
static double valid_ratio(const uint8_t *d, unsigned w, unsigned h)
{
	unsigned long n = 0;

	for (unsigned y = 2; y + 2 < h; y++)
		for (unsigned x = 2; x + 2 < w; x++)
			n += d[(size_t)y * w + x] != 0;
	return (double)n / ((w - 4) * (h - 4));
}

static double lr_check(const uint8_t *Dl, const uint8_t *Drf, uint8_t *out, unsigned w, unsigned h)
{
	unsigned long tot = 0, keep = 0;

	for (unsigned y = 0; y < h; y++) {
		const uint8_t *l = Dl + (size_t)y * w, *r = Drf + (size_t)y * w;
		uint8_t *o = out + (size_t)y * w;

		for (unsigned x = 0; x < w; x++) {
			int d = l[x], dr;

			o[x] = 0;
			if (!d || (unsigned)d > x)
				continue;
			tot++;
			dr = r[w - 1 - (x - d)];
			if (dr - d <= 1 && d - dr <= 1) {
				o[x] = d;
				keep++;
			}
		}
	}
	return tot ? (double)keep / tot : 0;
}

/* 依 USB 韌體版本（sysfs bcdDevice）找左相機：符合的是左，另一台是右 */
static int pick_by_bcd(const char *bcd, struct side *L, struct side *R)
{
	static char dev[2][16];
	int nl = 0, nr = 0;

	for (int i = 0; i < 10; i++) {
		char path[96], val[16] = "";
		FILE *fp;

		snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/device/../bcdDevice", i);
		fp = fopen(path, "r");
		if (!fp)
			continue;
		if (fscanf(fp, "%15s", val) != 1)
			val[0] = 0;
		fclose(fp);
		if (!strcasecmp(val, bcd)) {
			snprintf(dev[0], sizeof(dev[0]), "/dev/video%d", i);
			nl++;
		} else {
			snprintf(dev[1], sizeof(dev[1]), "/dev/video%d", i);
			nr++;
		}
	}
	if (nl != 1 || nr != 1) {
		fprintf(stderr, "-L %s: need exactly one camera with that bcdDevice and one other "
			"(found %d and %d)\n", bcd, nl, nr);
		return -1;
	}
	L->dev = dev[0];
	R->dev = dev[1];
	return 0;
}

/*
 * HDMI 顯示在另一條 thread 執行：主迴圈把要顯示的影像複製過來就繼續處理下一對；
 * 顯示 thread 畫完後取最新的一張，來不及畫的直接被新的蓋掉，顯示較慢不會拖慢量測。
 */
struct show {
	struct hdmi *hd;
	struct refine *ref;        /* NULL = 不做補洞與修邊 */
	struct hdmi_view v[2];     /* 影像指標指向同編號的 buf */
	uint8_t *buf[2];           /* 左、右、視差、一致性檢查後的視差、修邊結果 */
	int in;                    /* 主迴圈寫入的緩衝區；另一個由顯示 thread 使用 */
	size_t npx;
	pthread_t th;
	pthread_mutex_t mu;
	pthread_cond_t cv;
	int started, pending, quit;
	unsigned long frames;
	double t_ref, t_draw;      /* 累計時間（微秒） */
};

static void *show_thread(void *arg)
{
	struct show *s = arg;

	pthread_mutex_lock(&s->mu);
	for (;;) {
		struct hdmi_view *v;
		double t0, t1, t2;

		while (!s->pending && !s->quit)
			pthread_cond_wait(&s->cv, &s->mu);
		if (s->quit)
			break;
		v = &s->v[s->in];
		s->in = !s->in;
		s->pending = 0;
		pthread_mutex_unlock(&s->mu);
		t0 = now_us();
		if (s->ref)
			refine_run(s->ref, v->checked, v->left, (uint8_t *)v->refined);
		t1 = now_us();
		hdmi_draw(s->hd, v);
		t2 = now_us();
		pthread_mutex_lock(&s->mu);
		s->t_ref += t1 - t0;
		s->t_draw += t2 - t1;
		s->frames++;
	}
	pthread_mutex_unlock(&s->mu);
	return NULL;
}

static int show_start(struct show *s, struct hdmi *hd, unsigned w, unsigned h, int edge)
{
	memset(s, 0, sizeof(*s));
	s->hd = hd;
	s->npx = (size_t)w * h;
	s->buf[0] = malloc(5 * s->npx);
	s->buf[1] = malloc(5 * s->npx);
	if (!s->buf[0] || !s->buf[1] || (edge && !(s->ref = refine_new(w, h))))
		return -1;
	pthread_mutex_init(&s->mu, NULL);
	pthread_cond_init(&s->cv, NULL);
	if (pthread_create(&s->th, NULL, show_thread, s))
		return -1;
	s->started = 1;
	return 0;
}

static void show_post(struct show *s, const struct hdmi_view *src)
{
	struct hdmi_view *v;
	uint8_t *b;

	pthread_mutex_lock(&s->mu);
	v = &s->v[s->in];
	b = s->buf[s->in];
	*v = *src;
	v->left = memcpy(b, src->left, s->npx);
	v->right = memcpy(b + s->npx, src->right, s->npx);
	v->disp = memcpy(b + 2 * s->npx, src->disp, s->npx);
	if (src->checked)
		v->checked = memcpy(b + 3 * s->npx, src->checked, s->npx);
	v->refined = s->ref ? b + 4 * s->npx : NULL;
	s->pending = 1;
	pthread_cond_signal(&s->cv);
	pthread_mutex_unlock(&s->mu);
}

static void show_stop(struct show *s)
{
	if (s->started) {
		pthread_mutex_lock(&s->mu);
		s->quit = 1;
		pthread_cond_signal(&s->cv);
		pthread_mutex_unlock(&s->mu);
		pthread_join(s->th, NULL);
	}
	refine_free(s->ref);
	free(s->buf[0]);
	free(s->buf[1]);
}

static void usage(void)
{
	fprintf(stderr,
		"usage: stereo_cam [-l devL] [-r devR] [-w W] [-h H] [-f fps] [-n pairs]\n"
		"                  [-m rect.bin] [-F f_px] [-B baseline_m] [-c roiW,roiH]\n"
		"                  [-o dir -s every] [-N] [-L bcdDevice]\n"
		"  -N  capture only (no stereo_ip), e.g. checkerboard images for calibration\n"
		"  -L  left camera = the one whose USB bcdDevice matches (e.g. 0012), right = the other\n"
		"  -H  show left / right / disparity / distance on HDMI (800x600)\n"
		"  -C  left-right consistency check (stereo_ip runs twice per pair)\n"
		"  -T  host:port  stream images, disparity and distance to a PC (stereo_view.py)\n"
		"  -A  cost aggregation in stereo_ip\n"
		"  -D  search limit: only disparities <= N are compared (default 0 = no limit)\n"
		"  -E  HDMI: temporal filter, fill holes, align edges, overlay on camera (with -H -C); display only,\n"
		"      distance still uses the checked disparity\n"
		"  -S  disparity shown as full-scale red on HDMI (default 32)\n"
		"  -R  rectify on the ARM even if the bitstream has the rectification unit\n"
		"  -V  with FPGA rectification: also rectify on the ARM and count differing pixels\n"
		"  -U  uniqueness check in stereo_ip: reject if (c2 - c1) * 64 < c1 * U (0 ~ 63, default 0 = off)\n"
		"  -X  texture threshold in stereo_ip: reject if c2 - c1 < X (default 0 = off)\n"
		"      c1 = best cost, c2 = best cost at least 2 disparities away; rejected pixels get disparity 0\n"
		"  -Q  with -C: left-right check on the ARM (two stereo_ip runs) even if the bitstream can do it\n"
		"  -G  N  auto-align at start: measure the row error of N image pairs (scene features, no checkerboard)\n"
		"         and correct the right camera's map (vertical shift, roll, vertical scale), then zoom both\n"
		"         images just enough to remove the black borders (f is scaled with it), e.g. -G 10\n");
}

int main(int argc, char **argv)
{
	/* fd = -1：cam_open 失敗時 cam_close 不會去關到 fd 0 */
	struct side L = { .dev = "/dev/video0", .cam.fd = -1 }, R = { .dev = "/dev/video1", .cam.fd = -1 };
	const char *rect = NULL, *outdir = NULL, *left_bcd = NULL;
	unsigned align_n = 0;
	double al_before = 0, al_after = 0, al_zoom = 1;
	int aligned = 0;
	unsigned w = 320, h = 240, fps = 30, every = 0, rw = 0, rh = 0;
	unsigned long npairs = 0, n = 0, n_sec = 0, saved = 0;
	unsigned dlim = 0, win, uniq = 0, tex = 0, filt_set = 0;
	int hw_lr = 0, sw_lr = 0;
	unsigned scale = 32;              /* HDMI 色階上限（視差） */
	int use_hw = 1, use_hdmi = 0, use_lr = 0, use_agg = 0, use_edge = 0, opt, sfd = -1, ret = 1;
	int sw_rect = 0, verify = 0, hw_rect = 0, need_img;
	struct rect_hw rh_ = { .mfd = -1 };
	size_t off_raw = 0;
	double s_rect = 0;
	unsigned long v_diff = 0, v_pairs = 0;
	uint8_t *dl = NULL, *dr = NULL, *dc = NULL, *fl = NULL;	/* -C 用的一般記憶體緩衝區 */
	double s_lr = 0;
	struct hdmi hd = { .fd = -1 };
	struct show show = { .started = 0 };
	struct net_view nv = { .fd = -1 };
	const char *net_dst = NULL;
	double cur_fps = 0, cur_hw = 0, cur_lr = 0;
	float fpx = 0, base = 0;
	struct stereo_info info;
	uint8_t *dma = NULL;
	double half, t_sec, t_first = 0, t_last = 0;
	double s_dt = 0, s_conv = 0, s_hw = 0, s_cyc = 0, s_inl = 0, s_med = 0, dest;
	unsigned long n_med = 0, drop_sec = 0, skip_sec = 0;

	while ((opt = getopt(argc, argv, "l:r:w:h:f:n:m:F:B:c:o:s:NL:HCET:AS:D:RVU:X:QG:")) != -1) {
		switch (opt) {
		case 'l': L.dev = optarg; break;
		case 'r': R.dev = optarg; break;
		case 'w': w = strtoul(optarg, NULL, 0); break;
		case 'h': h = strtoul(optarg, NULL, 0); break;
		case 'f': fps = strtoul(optarg, NULL, 0); break;
		case 'n': npairs = strtoul(optarg, NULL, 0); break;
		case 'm': rect = optarg; break;
		case 'F': fpx = strtof(optarg, NULL); break;
		case 'B': base = strtof(optarg, NULL); break;
		case 'c':
			if (sscanf(optarg, "%u,%u", &rw, &rh) != 2) {
				usage();
				return 1;
			}
			break;
		case 'o': outdir = optarg; break;
		case 's': every = strtoul(optarg, NULL, 0); break;
		case 'N': use_hw = 0; break;
		case 'L': left_bcd = optarg; break;
		case 'H': use_hdmi = 1; break;
		case 'C': use_lr = 1; break;
		case 'E': use_edge = 1; break;
		case 'T': net_dst = optarg; break;
		case 'A': use_agg = 1; break;
		case 'D': dlim = strtoul(optarg, NULL, 0); break;
		case 'S': scale = strtoul(optarg, NULL, 0); break;
		case 'R': sw_rect = 1; break;
		case 'V': verify = 1; break;
		case 'U': uniq = strtoul(optarg, NULL, 0); break;
		case 'X': tex = strtoul(optarg, NULL, 0); break;
		case 'Q': sw_lr = 1; break;
		case 'G': align_n = strtoul(optarg, NULL, 0); break;
		default: usage(); return 1;
		}
	}
	if (scale < 1 || scale >= DMAX) {
		fprintf(stderr, "-S: 1 ~ %d\n", DMAX - 1);
		return 1;
	}
	if (use_edge && (!use_hdmi || !use_lr)) {
		fprintf(stderr, "-E needs -H and -C\n");
		return 1;
	}
	if (outdir && !every)
		every = 30;
	if (left_bcd && pick_by_bcd(left_bcd, &L, &R) < 0)
		return 1;

	signal(SIGINT, on_sigint);
	signal(SIGTERM, on_sigint);

	if (cam_open(&L.cam, L.dev, w, h, fps) < 0 || cam_open(&R.cam, R.dev, w, h, fps) < 0)
		goto out;
	if (L.cam.width != R.cam.width || L.cam.height != R.cam.height) {
		fprintf(stderr, "cameras disagree on size: %ux%u vs %ux%u\n",
			L.cam.width, L.cam.height, R.cam.width, R.cam.height);
		goto out;
	}
	w = L.cam.width;
	h = L.cam.height;
	if (!rw || !rh || rw > w - 4 || rh > h - 4) {
		rw = w / 4;
		rh = h / 4;
	}
	cam_fixed_fps(&L.cam);
	cam_fixed_fps(&R.cam);
	half = 0.5e6 * L.cam.fps_num / L.cam.fps_den;
	printf("L %s, R %s: %ux%u YUYV, %u/%u s per frame, pair window +-%.1f ms\n",
	       L.dev, R.dev, w, h, L.cam.fps_num, L.cam.fps_den, half / 1e3);

	L.gray = malloc((size_t)w * h);
	R.gray = malloc((size_t)w * h);
	L.vgray = malloc((size_t)w * h);
	R.vgray = malloc((size_t)w * h);
	if (!L.gray || !R.gray || !L.vgray || !R.vgray)
		goto out;

	if (rect) {
		if (load_rect(rect, w, h, &L, &R, &fpx, &base) < 0)
			goto out;
		printf("rectification map %s loaded\n", rect);
	}
	if (fpx > 0 && base > 0)
		printf("f = %.1f px, B = %.4f m: Z = %.4f / d m, Z_min (d = %u) = %.3f m\n",
		       fpx, base, fpx * base, DMAX - 1, fpx * base / (DMAX - 1));
	else
		printf("f, B unknown (-m / -F -B): disparity only\n");
	printf("ROI %ux%u at image centre\n", rw, rh);

	if (use_hw) {
		sfd = open(DEV_STEREO, O_RDWR);
		if (sfd < 0) {
			perror(DEV_STEREO);
			goto out;
		}
		if (ioctl(sfd, STEREO_IOC_INFO, &info) < 0) {
			perror("STEREO_IOC_INFO");
			goto out;
		}
		if (w > info.max_w || (size_t)w * h > info.buf_size) {
			fprintf(stderr, "%ux%u too large for stereo_ip\n", w, h);
			goto out;
		}
		if (stereo_set_agg(sfd, use_agg, dlim, w, &win) < 0)
			goto out;
		printf("stereo_ip: D %u, cost aggregation %ux%u, search limit %u (0 = none)\n", info.dmax, win, win, dlim);
		/* -C：bitstream 支援時由 stereo_ip 做左右一致性檢查（FILT.LR，寬度 >= 192），每對只跑一次 */
		if (use_lr && !sw_lr && w >= 192 && stereo_set_filt_lr(uniq, tex, 1) == 0) {
			hw_lr = 1;
			filt_set = 1;
		} else if (uniq || tex) {
			if (stereo_set_filt(uniq, tex) < 0)
				goto out;
			filt_set = 1;
		} else {
			stereo_set_filt(0, 0);    /* 不含此功能的 bitstream 讀回 0，同樣成立 */
		}
		if (uniq || tex)
			printf("stereo_ip: uniqueness %u/64, texture threshold %u\n", uniq, tex);
		if (use_lr)
			printf("left-right check: %s\n", hw_lr ? "FPGA (one run per pair)" : "ARM (stereo_ip runs twice per pair)");
		dma = mmap(NULL, (size_t)info.buf_size * STEREO_NUM_BUF, PROT_READ | PROT_WRITE,
			   MAP_SHARED, sfd, 0);
		if (dma == MAP_FAILED) {
			dma = NULL;
			perror("mmap " DEV_STEREO);
			goto out;
		}
		/*
		 * FPGA 校正：每塊 DMA 緩衝區 = [校正後影像（stereo_ip 的 SRC）| 未校正灰階 | 查表]，各段 4 KB 對齊
		 */
		if (rect && !sw_rect) {
			size_t npx = (size_t)w * h, al = (npx + 4095) & ~(size_t)4095;
			size_t mapb = rect_map_words(w, h) * sizeof(uint64_t);
			int r = rect_hw_open(&rh_);

			if (r < 0)
				goto out;
			if (r > 0)
				printf("rectification: ARM (bitstream has no rectification unit)\n");
			else if (!L.hwmap || !R.hwmap)
				printf("rectification: ARM (FPGA needs an SRM2 map)\n");
			else if (w > rh_.max_w || w % 8)
				printf("rectification: ARM (FPGA needs width <= %u and a multiple of 8)\n", rh_.max_w);
			else if (L.span > rh_.k || R.span > rh_.k)
				printf("rectification: ARM (map needs %u / %u source rows, FPGA holds %u)\n",
				       L.span, R.span, rh_.k);
			else if (2 * al + mapb > info.buf_size)
				printf("rectification: ARM (map does not fit the %u-byte DMA buffer)\n", info.buf_size);
			else {
				off_raw = al;
				memcpy(dma + 2 * al, L.hwmap, mapb);
				memcpy(dma + info.buf_size + 2 * al, R.hwmap, mapb);
				rect_hw_addr(&rh_, info.phys[0] + al, info.phys[1] + al,
					     info.phys[0] + 2 * al, info.phys[1] + 2 * al);
				hw_rect = 1;
				printf("rectification: FPGA (source rows needed %u / %u of %u)%s\n",
				       L.span, R.span, rh_.k, verify ? ", checked against the ARM every pair" : "");
			}
			if (!hw_rect)
				rect_hw_close(&rh_);
		}
	}
	if (verify && !hw_rect) {
		fprintf(stderr, "-V needs FPGA rectification\n");
		goto out;
	}
	if (use_lr) {
		size_t npx = (size_t)w * h;

		dl = malloc(npx);
		dr = malloc(npx);
		dc = malloc(npx);
		fl = malloc(2 * npx);
		if (!use_hw || !dl || !dr || !dc || !fl) {
			fprintf(stderr, "-C needs stereo_ip (not with -N)\n");
			goto out;
		}
	}
	if (use_hdmi) {
		if (!use_hw) {
			fprintf(stderr, "-H needs stereo_ip (not with -N)\n");
			goto out;
		}
		if (hdmi_open(&hd, scale) < 0)
			goto out;
		if (show_start(&show, &hd, w, h, use_edge) < 0) {
			fprintf(stderr, "cannot start the display thread\n");
			goto out;
		}
	}
	if (net_dst) {
		if (!use_hw) {
			fprintf(stderr, "-T needs stereo_ip (not with -N)\n");
			goto out;
		}
		if (net_view_open(&nv, net_dst) < 0)
			goto out;
	}
	if (outdir)
		mkdir(outdir, 0755);

	need_img = use_hdmi || net_dst || outdir || verify;
	if (cam_start(&L.cam) < 0 || cam_start(&R.cam) < 0)
		goto out;
	if (align_n) {
		if (!rect || !R.srm) {
			fprintf(stderr, "-G needs -m rect.bin\n");
			goto out;
		}
		aligned = auto_align(&L, &R, w, h, DMAX - 1, align_n, rect, &al_before, &al_after, &al_zoom);
		if (aligned < 0)
			goto out;
		if (al_zoom > 1) {
			fpx *= al_zoom;
			printf("auto-align: f = %.1f px, Z = %.4f / d m\n", fpx, fpx * base);
		}
		if (hw_rect) {
			size_t al = off_raw, mapb = rect_map_words(w, h) * sizeof(uint64_t);

			if (L.span > rh_.k || R.span > rh_.k) {
				fprintf(stderr, "auto-align: corrected map needs %u / %u source rows, FPGA holds %u\n",
					L.span, R.span, rh_.k);
				goto out;
			}
			memcpy(dma + 2 * al, L.hwmap, mapb);
			memcpy(dma + info.buf_size + 2 * al, R.hwmap, mapb);
		}
	}

	t_sec = now_us();
	while (!stop && (!npairs || n < npairs)) {
		double dt, t0, t1, t2;
		const uint8_t *D = NULL;

		if (grab(&L) < 0 || grab(&R) < 0)
			goto out;
		if (!L.have || !R.have)
			continue;

		/* 配對：時間差超過半個 frame，丟掉較舊的那張再取下一張 */
		dt = L.f.t_us - R.f.t_us;
		if (dt > half) {
			release(&R);
			R.skipped++;
			continue;
		}
		if (dt < -half) {
			release(&L);
			L.skipped++;
			continue;
		}

		t0 = now_us();
		{
			/* Zynq 有兩顆 Cortex-A9：右圖交給另一條 thread，同時做左圖 */
			struct gray_job jl = { &L, hw_rect, verify, w, h }, jr = { &R, hw_rect, verify, w, h };
			pthread_t th;
			int threaded = pthread_create(&th, NULL, gray_thread, &jr) == 0;

			gray_job_run(&jl);
			if (threaded)
				pthread_join(th, NULL);
			else
				gray_job_run(&jr);
		}
		if (!n)
			t_first = L.f.t_us;
		t_last = L.f.t_us;
		release(&L);
		release(&R);
		t1 = now_us();
		s_conv += t1 - t0;
		s_dt += dt < 0 ? -dt : dt;

		if (use_hw) {
			struct stereo_run run;
			size_t npx = (size_t)w * h;

			/* DMA 緩衝區不經 cache，整塊 memcpy 比逐 byte 寫快；FPGA 校正時寫到未校正灰階那一段 */
			memcpy(dma + off_raw, L.gray, npx);
			memcpy(dma + info.buf_size + off_raw, R.gray, npx);
			if (hw_rect)
				rect_hw_mode(&rh_, STEREO_RECT_EN);
			memset(&run, 0, sizeof(run));
			run.width = w;
			run.height = h;
			if (ioctl(sfd, STEREO_IOC_RUN, &run) < 0 || run.int_status != STEREO_INT_DONE) {
				fprintf(stderr, "STEREO_IOC_RUN failed: int 0x%x status 0x%x\n",
					run.int_status, run.status);
				goto out;
			}
			D = dma + 2 * (size_t)info.buf_size;
			if (hw_rect) {
				/* 校正後影像在 SRC_L、SRC_R；顯示、傳送、存檔、比對才需要讀回（MIRROR 那次會蓋掉） */
				s_rect += rect_hw_cycles(&rh_);
				if (need_img) {
					memcpy(L.gray, dma, npx);
					memcpy(R.gray, dma + info.buf_size, npx);
				}
				if (verify) {
					v_diff += count_diff(L.gray, L.vgray, npx) + count_diff(R.gray, R.vgray, npx);
					v_pairs++;
				}
			}
			if (hw_lr) {
				/* stereo_ip 已做完左右一致性檢查：D 就是檢查後的視差 */
				memcpy(dc, D, npx);
				s_lr += valid_ratio(dc, w, h);
				D = dc;
			} else if (use_lr && hw_rect) {
				/* 第二次：FPGA 直接輸出翻轉後的右圖當左、翻轉後的左圖當右 */
				memcpy(dl, D, npx);
				rect_hw_mode(&rh_, STEREO_RECT_EN | STEREO_RECT_MIRROR);
				memset(&run, 0, sizeof(run));
				run.width = w;
				run.height = h;
				if (ioctl(sfd, STEREO_IOC_RUN, &run) < 0 || run.int_status != STEREO_INT_DONE) {
					fprintf(stderr, "STEREO_IOC_RUN (right) failed\n");
					goto out;
				}
				memcpy(dr, D, npx);
				s_lr += lr_check(dl, dr, dc, w, h);
				D = dl;
			} else if (use_lr) {
				/* 第二次：翻轉後的右圖當左、翻轉後的左圖當右 */
				memcpy(dl, D, npx);
				flip_rows(R.gray, fl, w, h);
				flip_rows(L.gray, fl + npx, w, h);
				memcpy(dma, fl, npx);
				memcpy(dma + info.buf_size, fl + npx, npx);
				memset(&run, 0, sizeof(run));
				run.width = w;
				run.height = h;
				if (ioctl(sfd, STEREO_IOC_RUN, &run) < 0 || run.int_status != STEREO_INT_DONE) {
					fprintf(stderr, "STEREO_IOC_RUN (right) failed\n");
					goto out;
				}
				memcpy(dr, D, npx);
				s_lr += lr_check(dl, dr, dc, w, h);
				D = dl;          /* DMA 緩衝區已是右基準視差，之後一律用左基準 */
			}
			t2 = now_us();
			s_hw += t2 - t1;
			s_cyc += run.cycles;
			{
				double inl = roi_peak(use_lr ? dc : D, w, h, rw, rh, &dest);

				s_inl += inl;
				if (dest > 0) {
					s_med += dest;
					n_med++;
				}
				if (net_dst) {
					struct net_frame nf = {
						.left = L.gray, .right = R.gray, .disp = D,
						.checked = use_lr ? dc : NULL, .w = w, .h = h,
						.z_m = (dest > 0 && fpx > 0 && base > 0) ? fpx * base / dest : 0,
						.d_px = dest, .inlier = inl, .lr_keep = cur_lr,
						.fps = cur_fps, .hw_ms = cur_hw,
					};

					net_view_post(&nv, &nf);
				}
				if (use_hdmi) {
					struct hdmi_view v = {
						.left = L.gray, .right = R.gray, .disp = D,
						.checked = use_lr ? dc : NULL, .w = w, .h = h,
						.roi_w = rw, .roi_h = rh, .d_px = dest, .inlier = inl,
						.z_m = (dest > 0 && fpx > 0 && base > 0) ? fpx * base / dest : 0,
						.fps = cur_fps, .hw_ms = cur_hw, .lr_keep = cur_lr,
						.hw_lr = hw_lr, .fb_m = fpx * base,
						.align = align_n ? (aligned ? 1 : -1) : 0, .align_px = al_before,
						.align_res = al_after, .align_zoom = al_zoom,
					};

					show_post(&show, &v);
				}
			}
		}

		if (outdir && n % every == 0) {
			char path[256];

			snprintf(path, sizeof(path), "%s/L_%05lu.pgm", outdir, saved);
			save_pgm(path, L.gray, w, h, 255);
			snprintf(path, sizeof(path), "%s/R_%05lu.pgm", outdir, saved);
			save_pgm(path, R.gray, w, h, 255);
			if (D) {
				/* maxval 127：看圖軟體會自動拉到全亮度範圍，存的仍是原始視差值 */
				snprintf(path, sizeof(path), "%s/D_%05lu.pgm", outdir, saved);
				save_pgm(path, D, w, h, DMAX - 1);
			}
			saved++;
		}
		n++;
		n_sec++;

		t1 = now_us();
		if (t1 - t_sec >= 1e6) {
			double sec = (t1 - t_sec) / 1e6;
			unsigned long drop = L.cam.dropped + R.cam.dropped;
			unsigned long skip = L.skipped + R.skipped;

			printf("%6.2f pairs/s  drop %lu  skip %lu  |dt| %5.2f ms  gray %.2f ms",
			       n_sec / sec, drop - drop_sec, skip - skip_sec, s_dt / n_sec / 1e3,
			       s_conv / n_sec / 1e3);
			if (use_hw) {
				printf("  hw %.2f ms (%.0f clk)  ROI inlier %3.0f%%", s_hw / n_sec / 1e3,
				       s_cyc / n_sec, n_med ? 100 * s_inl / n_med : 0.0);
				if (hw_rect) {
					printf("  rect %.2f ms", info.aclk_hz ? s_rect / n_sec / info.aclk_hz * 1e3 : 0.0);
					if (verify)
						printf(" (ARM diff %lu px in %lu pairs)", v_diff, v_pairs);
				}
				cur_fps = n_sec / sec;
				cur_hw = s_hw / n_sec / 1e3;
				if (use_lr) {
					cur_lr = s_lr / n_sec;
					printf(hw_lr ? "  valid %3.0f%%" : "  LR keep %3.0f%%", 100 * cur_lr);
				}
				if (use_hdmi) {
					unsigned long k;
					double tr, td;

					pthread_mutex_lock(&show.mu);
					k = show.frames;
					tr = show.t_ref;
					td = show.t_draw;
					show.frames = 0;
					show.t_ref = show.t_draw = 0;
					pthread_mutex_unlock(&show.mu);
					printf("  hdmi %.1f fps (edge %.1f + draw %.1f ms)", k / sec,
					       k ? tr / k / 1e3 : 0, k ? td / k / 1e3 : 0);
				}
				if (n_med) {
					double d = s_med / n_med;

					printf("  d %6.2f", d);
					if (fpx > 0 && base > 0)
						printf("  Z %.3f m", fpx * base / d);
				} else {
					printf("  d  --");
				}
			}
			if (outdir)
				printf("  saved %lu", saved);
			printf("\n");
			fflush(stdout);
			t_sec = t1;
			n_sec = n_med = 0;
			s_dt = s_conv = s_hw = s_cyc = s_inl = s_med = s_lr = s_rect = 0;
			drop_sec = drop;
			skip_sec = skip;
		}
	}

	printf("total %lu pairs, %.2f pairs/s by camera timestamps, dropped L %lu R %lu, skipped L %lu R %lu\n",
	       n, n > 1 ? (n - 1) / ((t_last - t_first) / 1e6) : 0.0,
	       L.cam.dropped, R.cam.dropped, L.skipped, R.skipped);
	ret = 0;
out:
	release(&L);
	release(&R);
	show_stop(&show);
	if (use_hdmi)
		hdmi_close(&hd);
	net_view_close(&nv);
	cam_close(&L.cam);
	cam_close(&R.cam);
	if (verify && v_pairs)
		printf("FPGA vs ARM rectification: %lu differing pixels in %lu pairs\n", v_diff, v_pairs);
	rect_hw_close(&rh_);
	if (filt_set)
		stereo_set_filt(0, 0);            /* 其他程式（stereo_app）預期不檢查 */
	if (dma)
		munmap(dma, (size_t)info.buf_size * STEREO_NUM_BUF);
	if (sfd >= 0)
		close(sfd);
	free(L.gray);
	free(R.gray);
	free(L.vgray);
	free(R.vgray);
	free(L.hwmap);
	free(R.hwmap);
	free(L.map);
	free(R.map);
	free(L.srm);
	free(R.srm);
	free(dl);
	free(dr);
	free(dc);
	free(fl);
	return ret;
}
