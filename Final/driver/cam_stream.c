/*
 * cam_stream.c - 單顆 UVC 攝影機串流測試
 *
 * 每張：DQBUF → YUYV 取 Y 成灰階 → （-x）灰階同時當左右圖交給 stereo_ip → QBUF
 * 每秒印一次：fps、掉格數、灰階轉換時間、硬體時間。
 * 左右圖相同時，每個像素 d = 0 的代價為 0（最小），視差圖應全為 0，用來檢查整條路徑。
 *
 * 用法：
 *   cam_stream [-d /dev/video0] [-w 640] [-h 360] [-f 30] [-n 張數，0 = 直到 Ctrl-C]
 *              [-x]（每張送進 stereo_ip） [-o 資料夾 -s 每幾張存一次 PGM]
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "stereo.h"
#include "v4l2_cam.h"

#define DEV_STEREO "/dev/" STEREO_DEV_NAME

static volatile sig_atomic_t stop;

static void on_sigint(int sig)
{
	(void)sig;
	stop = 1;
}

static int save_pgm(const char *path, const uint8_t *p, unsigned w, unsigned h)
{
	FILE *f = fopen(path, "wb");

	if (!f) {
		perror(path);
		return -1;
	}
	fprintf(f, "P5\n%u %u\n255\n", w, h);
	fwrite(p, 1, (size_t)w * h, f);
	fclose(f);
	return 0;
}

static void usage(void)
{
	fprintf(stderr,
		"usage: cam_stream [-d dev] [-w W] [-h H] [-f fps] [-n frames] [-x] [-o dir -s every]\n"
		"  -x  run stereo_ip on every frame (left = right = camera gray, expect all-zero disparity)\n");
}

int main(int argc, char **argv)
{
	const char *dev = "/dev/video0", *outdir = NULL;
	unsigned w = 640, h = 360, fps = 30, every = 0;
	unsigned long nframes = 0, n = 0, n_sec = 0, bad = 0;
	int use_hw = 0, opt, sfd = -1, ret = 1;
	struct v4l2_cam cam;
	struct stereo_info info;
	uint8_t *gray = NULL, *dma = NULL;
	double t_sec, sum_conv = 0, sum_hw = 0, sum_cyc = 0, t_first = 0, t_last = 0;
	unsigned long drop_sec = 0;

	while ((opt = getopt(argc, argv, "d:w:h:f:n:xo:s:")) != -1) {
		switch (opt) {
		case 'd': dev = optarg; break;
		case 'w': w = strtoul(optarg, NULL, 0); break;
		case 'h': h = strtoul(optarg, NULL, 0); break;
		case 'f': fps = strtoul(optarg, NULL, 0); break;
		case 'n': nframes = strtoul(optarg, NULL, 0); break;
		case 'x': use_hw = 1; break;
		case 'o': outdir = optarg; break;
		case 's': every = strtoul(optarg, NULL, 0); break;
		default: usage(); return 1;
		}
	}
	if (outdir && !every)
		every = 30;

	signal(SIGINT, on_sigint);
	signal(SIGTERM, on_sigint);

	if (cam_open(&cam, dev, w, h, fps) < 0)
		return 1;
	w = cam.width;
	h = cam.height;
	cam_fixed_fps(&cam);
	printf("%s: %ux%u YUYV, stride %u, %u/%u s per frame, %u buffers\n",
	       dev, w, h, cam.stride, cam.fps_num, cam.fps_den, cam.nbuf);

	gray = malloc((size_t)w * h);
	if (!gray)
		goto out;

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
			fprintf(stderr, "%ux%u too large for stereo_ip (max_w %u, buf %u)\n",
				w, h, info.max_w, info.buf_size);
			goto out;
		}
		dma = mmap(NULL, (size_t)info.buf_size * STEREO_NUM_BUF, PROT_READ | PROT_WRITE,
			   MAP_SHARED, sfd, 0);
		if (dma == MAP_FAILED) {
			dma = NULL;
			perror("mmap " DEV_STEREO);
			goto out;
		}
		printf("stereo_ip: D = %u, max_w = %u\n", info.dmax, info.max_w);
	}

	if (cam_start(&cam) < 0)
		goto out;

	t_sec = now_us();
	while (!stop && (!nframes || n < nframes)) {
		struct cam_frame f;
		double t0, t1;
		int r = cam_grab(&cam, &f, 2000);

		if (r < 0)
			goto out;
		if (r > 0) {
			if (!stop)
				fprintf(stderr, "no frame for 2 s\n");
			continue;
		}

		t0 = now_us();
		yuyv_to_gray(f.yuyv, cam.stride, gray, w, h);
		t1 = now_us();
		cam_release(&cam, &f);
		sum_conv += t1 - t0;
		if (!n)
			t_first = f.t_us;
		t_last = f.t_us;

		if (use_hw) {
			struct stereo_run run;
			uint8_t *L = dma, *R = dma + info.buf_size, *D = dma + 2 * (size_t)info.buf_size;
			size_t i, npx = (size_t)w * h;

			/* DMA 緩衝區不經 cache，整塊 memcpy 比逐 byte 寫快 */
			memcpy(L, gray, npx);
			memcpy(R, gray, npx);
			memset(&run, 0, sizeof(run));
			run.width = w;
			run.height = h;
			t0 = now_us();
			if (ioctl(sfd, STEREO_IOC_RUN, &run) < 0 || run.int_status != STEREO_INT_DONE) {
				fprintf(stderr, "STEREO_IOC_RUN failed: int 0x%x status 0x%x\n",
					run.int_status, run.status);
				goto out;
			}
			t1 = now_us();
			sum_hw += t1 - t0;
			sum_cyc += run.cycles;
			for (i = 0; i < npx; i++)
				if (D[i]) {
					bad++;
					break;
				}
		}

		if (outdir && n % every == 0) {
			char path[256];

			snprintf(path, sizeof(path), "%s/cam_%05lu.pgm", outdir, n);
			save_pgm(path, gray, w, h);
			if (use_hw) {
				snprintf(path, sizeof(path), "%s/disp_%05lu.pgm", outdir, n);
				save_pgm(path, dma + 2 * (size_t)info.buf_size, w, h);
			}
		}
		n++;
		n_sec++;

		t1 = now_us();
		if (t1 - t_sec >= 1e6) {
			double dt = (t1 - t_sec) / 1e6;

			printf("%6.2f fps  dropped %lu  gray %.2f ms", n_sec / dt,
			       cam.dropped - drop_sec, sum_conv / n_sec / 1e3);
			if (use_hw)
				printf("  hw %.2f ms (%.0f clk)  nonzero-disp frames %lu",
				       sum_hw / n_sec / 1e3, sum_cyc / n_sec, bad);
			printf("\n");
			fflush(stdout);
			t_sec = t1;
			n_sec = 0;
			sum_conv = sum_hw = sum_cyc = 0;
			drop_sec = cam.dropped;
		}
	}

	printf("total %lu frames, %.2f fps by camera timestamps, dropped %lu",
	       n, n > 1 ? (n - 1) / ((t_last - t_first) / 1e6) : 0.0, cam.dropped);
	if (use_hw)
		printf(", frames with nonzero disparity %lu", bad);
	printf("\n");
	ret = (use_hw && bad) ? 2 : 0;
out:
	cam_close(&cam);
	if (dma)
		munmap(dma, (size_t)info.buf_size * STEREO_NUM_BUF);
	if (sfd >= 0)
		close(sfd);
	free(gray);
	return ret;
}
