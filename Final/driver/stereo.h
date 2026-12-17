/*
 * stereo.h - driver（stereo.c）和 application（stereo_app.c）共用的定義
 *
 * /dev/stereo 的用法：
 *   mmap()   對應 driver 配置的三塊 DMA 緩衝區（實體連續，stereo_ip 直接以 AXI4 存取）
 *              offset 0              左圖   STEREO_BUF_SIZE byte
 *              offset STEREO_BUF_SIZE 右圖
 *              offset 2 x STEREO_BUF_SIZE 視差圖
 *            影像為 8-bit 灰階，逐列緊密排列（一列 W byte，無 padding）
 *   ioctl()  STEREO_IOC_INFO 查詢硬體參數與緩衝區
 *            STEREO_IOC_RUN  設定寬高、啟動、睡著等中斷，回傳狀態與 PPA 計數器
 *            STEREO_IOC_RD_REG 讀單一暫存器（除錯用）
 *   poll()   執行中回 0，完成後回 POLLIN
 * 同一時間只有一個 RUN 會進入硬體，其他呼叫者排隊（mutex）。
 */
#ifndef STEREO_H
#define STEREO_H

#ifdef __KERNEL__
#include <linux/ioctl.h>
#include <linux/types.h>
#else
#include <sys/ioctl.h>
#include <stdint.h>
typedef uint32_t __u32;
#endif

#define STEREO_DEV_NAME     "stereo"
#define STEREO_REG_SPAN     0x40
#define STEREO_BUF_SIZE     0x100000    /* 每塊 1 MB，放得下 1280 x 720 */
#define STEREO_NUM_BUF      3

/* stereo_ip 暫存器 offset */
#define STEREO_CTRL         0x00        /* bit0 START（寫 1 啟動，自動清除） */
#define STEREO_STATUS       0x04        /* 見 STEREO_ST_* */
#define STEREO_INT_STATUS   0x08        /* bit0 DONE、bit1 ERR，寫 1 清除 */
#define STEREO_INT_ENABLE   0x0C
#define STEREO_SRC_L        0x10        /* 左圖實體位址 */
#define STEREO_SRC_R        0x14        /* 右圖實體位址 */
#define STEREO_DST          0x18        /* 視差圖實體位址（bit[7:0] 固定為 0） */
#define STEREO_WIDTH        0x1C
#define STEREO_HEIGHT       0x20
#define STEREO_PARAM        0x24        /* [15:0] D、[31:16] MAX_W（唯讀） */
#define STEREO_CYCLES       0x28        /* 以下為 PPA 計數器（唯讀，每次啟動清 0） */
#define STEREO_RD_BURSTS    0x2C
#define STEREO_WR_BURSTS    0x30
#define STEREO_IN_WAIT      0x34
#define STEREO_OUT_BLOCKED  0x38
#define STEREO_AGG          0x3C        /* [30:24] DLIM 搜尋上限（R/W，0 = 不限制）、[16] AGGR（R/W），兩者 START 時鎖定
                                         * [23:20] 聚合視窗邊長（唯讀）、[15:0] 代價聚合的最大寬度（唯讀，0 = 不支援）
                                         * driver 不改這個暫存器（ioctl 介面不變）：application 經 /dev/mem 設定，
                                         * 開啟後寬度超過 AGG_W 時 RUN 回傳 ERR（CFG_ERR） */
#define STEREO_AGG_ON       0x10000
#define STEREO_AGG_DLIM(n)  ((__u32)(n) << 24)
#define STEREO_AGG_WIN(v)   (((v) >> 20) & 0xF)

#define STEREO_ST_BUSY      0x01
#define STEREO_ST_DONE      0x02
#define STEREO_ST_SYNC_ERR  0x04
#define STEREO_ST_AXI_ERR   0x08
#define STEREO_ST_CFG_ERR   0x10

#define STEREO_INT_DONE     0x01
#define STEREO_INT_ERR      0x02

#define STEREO_MIN_SIZE     5           /* 寬、高至少 5（5 x 5 census 視窗） */

struct stereo_info {
	__u32 dmax;         /* 視差範圍 D（輸出 0 ~ D-1） */
	__u32 max_w;        /* 硬體 line buffer 支援的最大寬度 */
	__u32 buf_size;     /* 每塊緩衝區大小 */
	__u32 phys[STEREO_NUM_BUF];  /* 三塊緩衝區的實體位址（左、右、視差） */
	__u32 aclk_hz;      /* PL 時脈（device tree 的 clocks），0 = 未知 */
};

struct stereo_run {
	/* 輸入 */
	__u32 width;
	__u32 height;
	__u32 timeout_ms;   /* 0 = 預設 1000 ms */
	/* 輸出 */
	__u32 int_status;   /* ISR 收到的 INT_STATUS（DONE 或 ERR） */
	__u32 status;       /* 完成後的 STATUS */
	__u32 cycles;       /* busy 的 clk 數 */
	__u32 rd_bursts;
	__u32 wr_bursts;
	__u32 in_wait;      /* 輸入階段沒有收到像素的 clk 數 */
	__u32 out_blocked;  /* 運算核心輸出被擋住的 clk 數 */
	__u32 wall_us;      /* START 到 ISR 的時間（含中斷延遲） */
};

struct stereo_reg {
	__u32 offset;
	__u32 value;
};

#define STEREO_IOC_MAGIC    's'
#define STEREO_IOC_INFO     _IOR(STEREO_IOC_MAGIC, 1, struct stereo_info)
#define STEREO_IOC_RUN      _IOWR(STEREO_IOC_MAGIC, 2, struct stereo_run)
#define STEREO_IOC_RD_REG   _IOWR(STEREO_IOC_MAGIC, 3, struct stereo_reg)

#endif
