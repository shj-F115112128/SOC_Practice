/*
 * v4l2_cam.h - UVC 攝影機（V4L2）擷取：開啟、設定格式與 fps、mmap 串流、取出灰階
 *
 * 一個 struct v4l2_cam 對應一顆攝影機（/dev/videoN），可同時開多顆。
 * cam_open：YUYV（YUV 4:2:2，每像素 2 byte：Y0 U Y1 V），灰階 = 每像素的 Y。
 * cam_open_mjpeg：每張是一個 JPEG 檔，佔用的 USB 頻寬較小，兩顆可同時開 640 x 480。
 */
#ifndef V4L2_CAM_H
#define V4L2_CAM_H

#include <stdint.h>

#define CAM_NUM_BUF 4

struct v4l2_cam {
	int fd;
	const char *dev;
	unsigned width, height;     /* 實際設定成功的寬高 */
	unsigned stride;            /* 一列的 byte 數（bytesperline） */
	unsigned fps_num, fps_den;  /* 實際的 frame interval = fps_num / fps_den 秒 */
	unsigned nbuf;
	void *buf[CAM_NUM_BUF];
	unsigned buf_len[CAM_NUM_BUF];
	int streaming;
	uint32_t last_seq;          /* 上一張的 sequence，用來算掉了幾張 */
	unsigned long dropped;
};

struct cam_frame {
	const uint8_t *yuyv;        /* 指向 mmap 緩衝區，cam_release() 前有效 */
	unsigned bytes;             /* 資料長度（MJPEG 每張不同） */
	unsigned index;             /* 緩衝區編號 */
	uint32_t sequence;          /* driver 的畫面序號 */
	double t_us;                /* 擷取時間（CLOCK_MONOTONIC，微秒） */
};

/* 開啟並設定 YUYV width x height、fps；回傳 0 成功 */
int cam_open(struct v4l2_cam *c, const char *dev, unsigned width, unsigned height, unsigned fps);
/* 同上，格式為 MJPEG：cam_frame 的 yuyv 指向 JPEG 資料，長度為 bytes */
int cam_open_mjpeg(struct v4l2_cam *c, const char *dev, unsigned width, unsigned height, unsigned fps);
/* 關閉自動曝光優先，讓光線不足時仍維持 fps（失敗只警告） */
void cam_fixed_fps(struct v4l2_cam *c);
int cam_start(struct v4l2_cam *c);
/* 等下一張（timeout_ms），成功回 0，逾時回 1，錯誤回 -1 */
int cam_grab(struct v4l2_cam *c, struct cam_frame *f, int timeout_ms);
/* 用完的緩衝區還給 driver */
int cam_release(struct v4l2_cam *c, const struct cam_frame *f);
void cam_close(struct v4l2_cam *c);

/* YUYV → 8-bit 灰階（取 Y），dst 一列 width byte、緊密排列 */
void yuyv_to_gray(const uint8_t *src, unsigned stride, uint8_t *dst, unsigned width, unsigned height);

double now_us(void);

#endif
