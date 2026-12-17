/*
 * calib_cam.c - 拍攝校正照片用：兩顆 UVC 攝影機以 MJPEG 擷取，成對傳到電腦
 *
 * 電腦端執行 calib/capture_pc.py --board，即時顯示、尋找棋盤格並自動存檔。
 * 每對送出：char "MJP1"、u32 左長度、u32 右長度、i32 左右時間差（微秒），接著左、右兩個 JPEG（little-endian）。
 * 左右取時間最接近的一對；拍校正照片時棋盤格靜止，時間差不影響結果。
 *
 * 用法：calib_cam -T 電腦IP:port [-L 左相機 bcdDevice] [-w 640] [-h 480] [-f 30] [-r 每秒最多幾對，預設 10] [-n 對數]
 */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#include "v4l2_cam.h"

static volatile sig_atomic_t stop;

static void on_sig(int s)
{
	(void)s;
	stop = 1;
}

/* 左相機：USB 韌體版本（sysfs bcdDevice）等於 bcd 的 /dev/videoN；找不到回傳 -1 */
static int left_index(const char *bcd)
{
	int i, found = -1;

	for (i = 0; i < 2; i++) {
		char path[96], val[16] = "";
		FILE *fp;

		snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/device/../bcdDevice", i);
		fp = fopen(path, "r");
		if (!fp)
			return -1;
		if (fscanf(fp, "%15s", val) == 1 && !strcasecmp(val, bcd))
			found = found < 0 ? i : -2;
		fclose(fp);
	}
	return found;
}

static int send_all(int fd, const void *p, size_t n)
{
	const char *b = p;

	while (n) {
		ssize_t r = send(fd, b, n, MSG_NOSIGNAL);

		if (r <= 0) {
			perror("send");
			return -1;
		}
		b += r;
		n -= r;
	}
	return 0;
}

int main(int argc, char **argv)
{
	static const char *dev[2] = { "/dev/video0", "/dev/video1" };
	struct v4l2_cam c[2] = { { .fd = -1 }, { .fd = -1 } };
	struct cam_frame f[2];
	uint8_t *jpg[2] = { NULL, NULL };           /* 各相機最新一張的複本 */
	unsigned len[2] = { 0, 0 }, cap = 0, w = 640, h = 480, fps = 30, rate = 10;
	double t[2] = { 0, 0 }, t_next = 0, t_sec;
	unsigned long n = 0, npairs = 0, cnt[2] = { 0, 0 };
	const char *dst = NULL, *bcd = NULL;
	char host[64];
	unsigned port;
	struct sockaddr_in a;
	int opt, i, li = 0, s = -1, ret = 1;

	while ((opt = getopt(argc, argv, "T:L:w:h:f:r:n:")) != -1) {
		switch (opt) {
		case 'T': dst = optarg; break;
		case 'L': bcd = optarg; break;
		case 'w': w = strtoul(optarg, NULL, 0); break;
		case 'h': h = strtoul(optarg, NULL, 0); break;
		case 'f': fps = strtoul(optarg, NULL, 0); break;
		case 'r': rate = strtoul(optarg, NULL, 0); break;
		case 'n': npairs = strtoul(optarg, NULL, 0); break;
		default: dst = NULL; optind = argc; break;
		}
	}
	memset(&a, 0, sizeof(a));
	a.sin_family = AF_INET;
	if (!dst || !rate || sscanf(dst, "%63[^:]:%u", host, &port) != 2 || !inet_aton(host, &a.sin_addr)) {
		fprintf(stderr, "usage: calib_cam -T host:port [-L bcdDevice] [-w 640] [-h 480] [-f 30] [-r pairs/s] [-n pairs]\n");
		return 1;
	}
	a.sin_port = htons(port);
	if (bcd && (li = left_index(bcd)) < 0) {
		fprintf(stderr, "-L %s: need exactly one of video0 / video1 with that bcdDevice\n", bcd);
		return 1;
	}
	signal(SIGINT, on_sig);
	signal(SIGTERM, on_sig);

	for (i = 0; i < 2; i++) {                   /* 0 = 左、1 = 右 */
		if (cam_open_mjpeg(&c[i], dev[i ? !li : li], w, h, fps) < 0)
			goto out;
		cam_fixed_fps(&c[i]);
		if (c[i].buf_len[0] > cap)
			cap = c[i].buf_len[0];
	}
	for (i = 0; i < 2; i++)
		if (!(jpg[i] = malloc(cap)))
			goto out;
	s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0 || connect(s, (struct sockaddr *)&a, sizeof(a)) < 0) {
		perror(dst);
		goto out;
	}
	if (cam_start(&c[0]) < 0 || cam_start(&c[1]) < 0)
		goto out;
	printf("L %s, R %s: %ux%u MJPEG, sending to %s\n", c[0].dev, c[1].dev, c[0].width, c[0].height, dst);

	t_sec = now_us();
	while (!stop && (!npairs || n < npairs)) {
		struct pollfd p[2] = { { c[0].fd, POLLIN, 0 }, { c[1].fd, POLLIN, 0 } };
		double now;

		i = poll(p, 2, 3000);
		if (i == 0) {
			fprintf(stderr, "no frame for 3 s\n");
			goto out;
		}
		if (i < 0)
			continue;
		for (i = 0; i < 2; i++) {
			if (!p[i].revents)
				continue;
			opt = cam_grab(&c[i], &f[i], 0);
			if (opt < 0)
				goto out;
			if (opt > 0)
				continue;
			if (f[i].bytes > 0 && f[i].bytes <= cap) {
				memcpy(jpg[i], f[i].yuyv, f[i].bytes);
				len[i] = f[i].bytes;
				t[i] = f[i].t_us;
				cnt[i]++;
			}
			cam_release(&c[i], &f[i]);
		}
		now = now_us();
		if (len[0] && len[1] && now >= t_next) {
			struct { char m[4]; uint32_t l, r; int32_t dt; } hd = { "", len[0], len[1], (int32_t)(t[0] - t[1]) };

			memcpy(hd.m, "MJP1", 4);
			if (send_all(s, &hd, sizeof(hd)) || send_all(s, jpg[0], len[0]) || send_all(s, jpg[1], len[1]))
				goto out;
			len[0] = len[1] = 0;
			t_next = now + 1e6 / rate;
			n++;
		}
		if (now - t_sec >= 2e6) {
			printf("sent %lu pairs, camera L %.1f fps, R %.1f fps\n", n, cnt[0] / ((now - t_sec) / 1e6),
			       cnt[1] / ((now - t_sec) / 1e6));
			fflush(stdout);
			cnt[0] = cnt[1] = 0;
			t_sec = now;
		}
	}
	ret = 0;
out:
	if (s >= 0)
		close(s);
	cam_close(&c[0]);
	cam_close(&c[1]);
	free(jpg[0]);
	free(jpg[1]);
	return ret;
}
