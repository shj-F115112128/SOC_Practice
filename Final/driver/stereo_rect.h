/*
 * stereo_rect.h - stereo_ip 的硬體校正（rect_unit，暫存器 0x40 ~ 0x54）
 *
 * driver 的 ioctl 介面不變：application 經 /dev/mem 設定 RECT、RAW_L/R、MAP_L/R，再照常 STEREO_IOC_RUN。
 * RECT.EN = 1 時 stereo_ip 先把 RAW_L、RAW_R 的未校正灰階依查表校正，寫到 SRC_L、SRC_R（driver 設定的左右圖緩衝區），
 * 再照常算視差；RECT.MIRROR = 1 時改為「校正後右圖翻轉 → SRC_L、校正後左圖翻轉 → SRC_R」，給左右一致性檢查的第二次用。
 *
 * 硬體查表（DDR，64 bit word）：每一輸出列 = 列標頭 + W/2 個像素 word，格式見 rtl/rect_unit.vhd、model/rect_golden.py
 *   列標頭 bit 10:0 = YMIN（本列之後用到的最小 y0）、bit 26:16 = NEED（本列之前用到的最大 y0 + 2）
 *   像素   bit 10:0 = x0、21:11 = y0、25:22 = fx、29:26 = fy、31 = 影像外
 * 硬體一次只存 K 列原圖（RECT bit 15:8），查表需滿足 NEED − YMIN <= K。
 */
#ifndef STEREO_RECT_H
#define STEREO_RECT_H

#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

#include "stereo.h"
#include "stereo_agg.h"

#define STEREO_RECT         0x40        /* bit0 EN、bit1 MIRROR；bit 15:8 K、bit 31:16 最大寬度（唯讀） */
#define STEREO_RAW_L        0x44
#define STEREO_RAW_R        0x48
#define STEREO_MAP_L        0x4C
#define STEREO_MAP_R        0x50
#define STEREO_RECT_CYCLES  0x54
#define STEREO_RECT_EN      0x1
#define STEREO_RECT_MIRROR  0x2
#define RECT_SRC_NONE       0xFFFFFFFFu

struct rect_hw {
	int mfd;
	volatile uint32_t *regs;
	unsigned k, max_w;          /* 0 = bitstream 不含校正 */
};

/* 對應暫存器；回傳 0 = 有校正硬體、1 = bitstream 不含校正、-1 = 錯誤 */
static inline int rect_hw_open(struct rect_hw *r)
{
	uint32_t v;

	r->regs = NULL;
	r->mfd = open("/dev/mem", O_RDWR | O_SYNC);
	if (r->mfd < 0) {
		perror("/dev/mem");
		return -1;
	}
	r->regs = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, r->mfd, STEREO_REG_PHYS);
	if (r->regs == MAP_FAILED) {
		perror("mmap stereo regs");
		r->regs = NULL;
		close(r->mfd);
		r->mfd = -1;
		return -1;
	}
	v = r->regs[STEREO_RECT / 4];
	r->k = (v >> 8) & 0xFF;
	r->max_w = v >> 16;
	return r->k && r->max_w ? 0 : 1;
}

static inline void rect_hw_close(struct rect_hw *r)
{
	if (r->regs) {
		if (r->k)
			r->regs[STEREO_RECT / 4] = 0;     /* 其他程式（stereo_app）預期不校正 */
		munmap((void *)r->regs, 0x1000);
	}
	if (r->mfd >= 0)
		close(r->mfd);
	r->regs = NULL;
	r->mfd = -1;
}

static inline void rect_hw_mode(struct rect_hw *r, uint32_t mode)
{
	r->regs[STEREO_RECT / 4] = mode;
}

static inline uint32_t rect_hw_cycles(struct rect_hw *r)
{
	return r->regs[STEREO_RECT_CYCLES / 4];
}

static inline void rect_hw_addr(struct rect_hw *r, uint32_t raw_l, uint32_t raw_r, uint32_t map_l, uint32_t map_r)
{
	r->regs[STEREO_RAW_L / 4] = raw_l;
	r->regs[STEREO_RAW_R / 4] = raw_r;
	r->regs[STEREO_MAP_L / 4] = map_l;
	r->regs[STEREO_MAP_R / 4] = map_r;
}

/* 查表 word 數 */
static inline size_t rect_map_words(unsigned w, unsigned h)
{
	return (size_t)h * (1 + w / 2);
}

/*
 * 一顆相機的查表 → 硬體格式。src[i]：原圖左上鄰點 (x0, y0)、fx、fy，RECT_SRC_NONE = 影像外；
 * 以 SRM2 的編碼傳入（bit 0~23 = y0 × w + x0，bit 24~27 fx，28~31 fy）。
 * out 需 rect_map_words(w, h) 個 word。回傳需要的原圖列數 max(NEED − YMIN)，大於 k 時硬體放不下。
 */
static inline unsigned rect_build_map(const uint32_t *src, unsigned w, unsigned h, uint64_t *out)
{
	int *rmin = malloc(h * sizeof(int)), *rmax = malloc(h * sizeof(int));
	unsigned y, x, span = 0;
	int ymin, need;

	if (!rmin || !rmax) {
		free(rmin);
		free(rmax);
		return ~0u;
	}
	for (y = 0; y < h; y++) {
		rmin[y] = 1 << 20;
		rmax[y] = -1;
		for (x = 0; x < w; x++) {
			uint32_t m = src[(size_t)y * w + x];
			int y0;

			if (m == RECT_SRC_NONE)
				continue;
			y0 = (m & 0xFFFFFF) / w;
			if (y0 < rmin[y])
				rmin[y] = y0;
			if (y0 > rmax[y])
				rmax[y] = y0;
		}
	}
	/* YMIN = 後綴最小值、NEED = 前綴最大值 + 2 */
	for (ymin = h - 1, y = h; y-- > 0;) {
		if (rmin[y] < ymin)
			ymin = rmin[y];
		rmin[y] = ymin;
	}
	for (need = 0, y = 0; y < h; y++) {
		uint64_t *row = out + (size_t)y * (1 + w / 2);

		if (rmax[y] + 2 > need)
			need = rmax[y] + 2;
		if (need - rmin[y] > (int)span)
			span = need - rmin[y];
		row[0] = (uint64_t)rmin[y] | ((uint64_t)need << 16);
		for (x = 0; x < w; x += 2) {
			uint64_t e[2];

			for (int k = 0; k < 2; k++) {
				uint32_t m = src[(size_t)y * w + x + k];
				uint32_t idx = m & 0xFFFFFF;

				e[k] = m == RECT_SRC_NONE ? 0x80000000u :
				       (idx % w) | ((idx / w) << 11) | (((m >> 24) & 15) << 22) | ((m >> 28) << 26);
			}
			row[1 + x / 2] = e[0] | (e[1] << 32);
		}
	}
	free(rmin);
	free(rmax);
	return span;
}

#endif
