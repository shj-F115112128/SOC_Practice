/*
 * stereo_agg.h - 設定 stereo_ip 的代價聚合與搜尋上限（AGG 暫存器 0x3C）
 *
 * driver 的 ioctl 介面不變，application 經 /dev/mem 直接寫暫存器；
 * 聚合的寬度上限（AGG bit 15:0）以 STEREO_IOC_RD_REG 讀，讀回 0 表示 bitstream 不含聚合。
 * 暫存器實體位址為 Block Design 的設定（Address Editor：stereo 0x43C00000）。
 */
#ifndef STEREO_AGG_H
#define STEREO_AGG_H

#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "stereo.h"

#define STEREO_REG_PHYS 0x43C00000u

/*
 * on = 1 開啟聚合、0 關閉；dlim：只比較 d <= dlim，0 = 不限制；width 為接下來要處理的寬度。
 * 成功回傳 0，*win = 聚合視窗邊長（沒開為 0）
 */
static inline int stereo_set_agg(int sfd, int on, unsigned dlim, unsigned width, unsigned *win)
{
	struct stereo_reg rg = { .offset = STEREO_AGG };
	volatile uint32_t *regs;
	uint32_t want = (on ? STEREO_AGG_ON : 0) | STEREO_AGG_DLIM(dlim);
	const uint32_t mask = STEREO_AGG_ON | STEREO_AGG_DLIM(127);
	unsigned agg_w;
	int mfd, ok;

	*win = 0;
	if (dlim > 127) {
		fprintf(stderr, "search limit must be 0 ~ 127\n");
		return -1;
	}

	if (ioctl(sfd, STEREO_IOC_RD_REG, &rg) < 0) {
		perror("STEREO_IOC_RD_REG");
		return -1;
	}
	agg_w = rg.value & 0xFFFF;
	if (on && (!agg_w || width > agg_w)) {
		fprintf(stderr, "aggregation: %s (width %u, AGG_W %u)\n",
			agg_w ? "image too wide" : "not in this bitstream", width, agg_w);
		return -1;
	}
	if (on)                           /* 視窗欄位為 0 時以 5x5 表示 */
		*win = STEREO_AGG_WIN(rg.value) ? STEREO_AGG_WIN(rg.value) : 5;
	if (!want && !agg_w)
		return 0;                 /* bitstream 不含聚合，不必關閉 */
	mfd = open("/dev/mem", O_RDWR | O_SYNC);
	if (mfd < 0) {
		perror("/dev/mem");
		return -1;
	}
	regs = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, STEREO_REG_PHYS);
	if (regs == MAP_FAILED) {
		perror("mmap stereo regs");
		close(mfd);
		return -1;
	}
	regs[STEREO_AGG / 4] = want;
	ok = (regs[STEREO_AGG / 4] & mask) == want;
	munmap((void *)regs, 0x1000);
	close(mfd);
	if (!ok)
		fprintf(stderr, "aggregation: AGG register did not take the value (search limit not in this bitstream?)\n");
	return ok ? 0 : -1;
}

#endif
