/*
 * v4l2_cam.c - UVC 攝影機擷取（見 v4l2_cam.h）
 *
 * 流程：VIDIOC_S_FMT（YUYV 寬高）→ VIDIOC_S_PARM（fps）→ VIDIOC_REQBUFS + mmap
 *       → 全部 QBUF → STREAMON → 迴圈 poll + DQBUF（取得一張）/ QBUF（還回去）
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <linux/videodev2.h>

#include "v4l2_cam.h"

static int xioctl(int fd, unsigned long req, void *arg)
{
	int r;

	do {
		r = ioctl(fd, req, arg);
	} while (r < 0 && errno == EINTR);
	return r;
}

double now_us(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

static int open_fmt(struct v4l2_cam *c, const char *dev, unsigned width, unsigned height, unsigned fps,
		    uint32_t pix)
{
	struct v4l2_capability cap;
	struct v4l2_format fmt;
	struct v4l2_streamparm parm;
	struct v4l2_requestbuffers req;
	unsigned i;

	memset(c, 0, sizeof(*c));
	c->fd = -1;
	c->dev = dev;
	c->fd = open(dev, O_RDWR | O_NONBLOCK);
	if (c->fd < 0) {
		fprintf(stderr, "%s: open: %s\n", dev, strerror(errno));
		return -1;
	}
	if (xioctl(c->fd, VIDIOC_QUERYCAP, &cap) < 0 ||
	    !(cap.capabilities & V4L2_CAP_VIDEO_CAPTURE) || !(cap.capabilities & V4L2_CAP_STREAMING)) {
		fprintf(stderr, "%s: not a streaming capture device\n", dev);
		goto fail;
	}

	memset(&fmt, 0, sizeof(fmt));
	fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	fmt.fmt.pix.width = width;
	fmt.fmt.pix.height = height;
	fmt.fmt.pix.pixelformat = pix;
	fmt.fmt.pix.field = V4L2_FIELD_NONE;
	if (xioctl(c->fd, VIDIOC_S_FMT, &fmt) < 0) {
		fprintf(stderr, "%s: VIDIOC_S_FMT: %s\n", dev, strerror(errno));
		goto fail;
	}
	if (fmt.fmt.pix.pixelformat != pix) {
		fprintf(stderr, "%s: %.4s not supported\n", dev, (const char *)&pix);
		goto fail;
	}
	c->width = fmt.fmt.pix.width;
	c->height = fmt.fmt.pix.height;
	c->stride = fmt.fmt.pix.bytesperline ? fmt.fmt.pix.bytesperline : c->width * 2;
	if (c->width != width || c->height != height)
		fprintf(stderr, "%s: asked %ux%u, got %ux%u\n", dev, width, height, c->width, c->height);

	memset(&parm, 0, sizeof(parm));
	parm.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	parm.parm.capture.timeperframe.numerator = 1;
	parm.parm.capture.timeperframe.denominator = fps;
	if (xioctl(c->fd, VIDIOC_S_PARM, &parm) < 0)
		fprintf(stderr, "%s: VIDIOC_S_PARM: %s (keep default fps)\n", dev, strerror(errno));
	c->fps_num = parm.parm.capture.timeperframe.numerator;
	c->fps_den = parm.parm.capture.timeperframe.denominator;

	memset(&req, 0, sizeof(req));
	req.count = CAM_NUM_BUF;
	req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	req.memory = V4L2_MEMORY_MMAP;
	if (xioctl(c->fd, VIDIOC_REQBUFS, &req) < 0 || req.count < 2) {
		fprintf(stderr, "%s: VIDIOC_REQBUFS: %s\n", dev, strerror(errno));
		goto fail;
	}
	c->nbuf = req.count > CAM_NUM_BUF ? CAM_NUM_BUF : req.count;
	for (i = 0; i < c->nbuf; i++) {
		struct v4l2_buffer b;

		memset(&b, 0, sizeof(b));
		b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
		b.memory = V4L2_MEMORY_MMAP;
		b.index = i;
		if (xioctl(c->fd, VIDIOC_QUERYBUF, &b) < 0) {
			fprintf(stderr, "%s: VIDIOC_QUERYBUF: %s\n", dev, strerror(errno));
			goto fail;
		}
		c->buf_len[i] = b.length;
		c->buf[i] = mmap(NULL, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, c->fd, b.m.offset);
		if (c->buf[i] == MAP_FAILED) {
			c->buf[i] = NULL;
			fprintf(stderr, "%s: mmap: %s\n", dev, strerror(errno));
			goto fail;
		}
	}
	return 0;
fail:
	cam_close(c);
	return -1;
}

int cam_open(struct v4l2_cam *c, const char *dev, unsigned width, unsigned height, unsigned fps)
{
	return open_fmt(c, dev, width, height, fps, V4L2_PIX_FMT_YUYV);
}

int cam_open_mjpeg(struct v4l2_cam *c, const char *dev, unsigned width, unsigned height, unsigned fps)
{
	return open_fmt(c, dev, width, height, fps, V4L2_PIX_FMT_MJPEG);
}

void cam_fixed_fps(struct v4l2_cam *c)
{
	struct v4l2_control ctl;

	ctl.id = V4L2_CID_EXPOSURE_AUTO_PRIORITY;
	ctl.value = 0;
	if (xioctl(c->fd, VIDIOC_S_CTRL, &ctl) < 0)
		fprintf(stderr, "%s: exposure_auto_priority=0: %s\n", c->dev, strerror(errno));
}

int cam_start(struct v4l2_cam *c)
{
	enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	unsigned i;

	for (i = 0; i < c->nbuf; i++) {
		struct v4l2_buffer b;

		memset(&b, 0, sizeof(b));
		b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
		b.memory = V4L2_MEMORY_MMAP;
		b.index = i;
		if (xioctl(c->fd, VIDIOC_QBUF, &b) < 0) {
			fprintf(stderr, "%s: VIDIOC_QBUF: %s\n", c->dev, strerror(errno));
			return -1;
		}
	}
	if (xioctl(c->fd, VIDIOC_STREAMON, &type) < 0) {
		/* ENOSPC = USB 頻寬不夠（另一顆攝影機已佔走） */
		fprintf(stderr, "%s: VIDIOC_STREAMON: %s\n", c->dev, strerror(errno));
		return -1;
	}
	c->streaming = 1;
	c->last_seq = (uint32_t)-1;
	c->dropped = 0;
	return 0;
}

int cam_grab(struct v4l2_cam *c, struct cam_frame *f, int timeout_ms)
{
	struct pollfd p = { .fd = c->fd, .events = POLLIN };
	struct v4l2_buffer b;
	int r;

	r = poll(&p, 1, timeout_ms);
	if (r < 0)
		return errno == EINTR ? 1 : -1;
	if (r == 0)
		return 1;

	memset(&b, 0, sizeof(b));
	b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	b.memory = V4L2_MEMORY_MMAP;
	if (xioctl(c->fd, VIDIOC_DQBUF, &b) < 0) {
		if (errno == EAGAIN)
			return 1;
		fprintf(stderr, "%s: VIDIOC_DQBUF: %s\n", c->dev, strerror(errno));
		return -1;
	}
	if (c->last_seq != (uint32_t)-1 && b.sequence > c->last_seq + 1)
		c->dropped += b.sequence - c->last_seq - 1;
	c->last_seq = b.sequence;

	f->yuyv = c->buf[b.index];
	f->bytes = b.bytesused;
	f->index = b.index;
	f->sequence = b.sequence;
	f->t_us = b.timestamp.tv_sec * 1e6 + b.timestamp.tv_usec;
	return 0;
}

int cam_release(struct v4l2_cam *c, const struct cam_frame *f)
{
	struct v4l2_buffer b;

	memset(&b, 0, sizeof(b));
	b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	b.memory = V4L2_MEMORY_MMAP;
	b.index = f->index;
	if (xioctl(c->fd, VIDIOC_QBUF, &b) < 0) {
		fprintf(stderr, "%s: VIDIOC_QBUF: %s\n", c->dev, strerror(errno));
		return -1;
	}
	return 0;
}

void cam_close(struct v4l2_cam *c)
{
	unsigned i;

	if (c->fd < 0)
		return;
	if (c->streaming) {
		enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;

		xioctl(c->fd, VIDIOC_STREAMOFF, &type);
		c->streaming = 0;
	}
	for (i = 0; i < CAM_NUM_BUF; i++)
		if (c->buf[i])
			munmap(c->buf[i], c->buf_len[i]);
	close(c->fd);
	c->fd = -1;
}

void yuyv_to_gray(const uint8_t *src, unsigned stride, uint8_t *dst, unsigned width, unsigned height)
{
	unsigned x, y;

	for (y = 0; y < height; y++) {
		const uint8_t *s = src + (size_t)y * stride;
		uint8_t *d = dst + (size_t)y * width;

		for (x = 0; x < width; x++)
			d[x] = s[2 * x];
	}
}
