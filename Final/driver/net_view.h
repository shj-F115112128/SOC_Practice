/*
 * net_view.h - 把每對影像的結果以 TCP 傳到電腦（電腦端 driver/stereo_view.py 顯示）
 *
 * 板子是 client，連到電腦的 host:port；另一條 thread 負責傳送，主迴圈只在傳送 thread 閒置時複製一份資料，
 * 網路較慢時自動跳過，不影響主迴圈的 fps。連線斷掉會每秒重連。
 *
 * 封包（little-endian）：
 *   char  magic[4] = "SVF1"
 *   u32   width, height, flags（bit0：含左右一致性檢查後的視差）
 *   f32   z_m, d_px, inlier, lr_keep, fps, hw_ms
 *   u8    left[w × h]、right[w × h]、disp[w × h]，flags bit0 時再加 checked[w × h]
 */
#ifndef NET_VIEW_H
#define NET_VIEW_H

#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

struct net_view {
	char host[64];
	int port;
	int fd;
	pthread_t th;
	pthread_mutex_t mu;
	pthread_cond_t cv;
	uint8_t *buf;
	size_t cap, len;
	int pending, sending, quit, started;
};

struct net_frame {
	const uint8_t *left, *right, *disp, *checked;   /* checked 可為 NULL */
	unsigned w, h;
	float z_m, d_px, inlier, lr_keep, fps, hw_ms;
};

int net_view_open(struct net_view *n, const char *host_port);   /* "192.168.1.10:5002" */
void net_view_post(struct net_view *n, const struct net_frame *f);
void net_view_close(struct net_view *n);

#endif
