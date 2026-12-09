/*
 * stereo_ip 上板測試（bare-metal，Zybo Z7-20）
 *
 * 由 xsct（run_board.tcl）先把左圖、右圖、golden 視差載入 DDR，並在 PARAM_ADDR 寫入參數：
 *   +0x00 magic 0x53544552（"STER"）  +0x04 寬  +0x08 高  +0x0C 執行次數
 * 程式流程（和之後的 Linux 驅動程式相同）：
 *   1. 視差區先填 0xA5（檢查有沒有沒寫到的像素），flush D-cache（HP0 不經過 cache）
 *   2. 寫 SRC_L / SRC_R / DST / WIDTH / HEIGHT、INT_ENABLE，寫 CTRL.START
 *   3. 等中斷（IRQ_F2P[0] = GIC ID 61），ISR 讀 INT_STATUS 後寫 1 清除
 *   4. 讀 STATUS 與 PPA 計數器，invalidate D-cache 後和 golden 逐像素比較
 *   最後測試錯誤路徑：WIDTH = 4 → CFG_ERR + ERR 中斷，且不應寫 DDR
 * 結果印在 UART1（115200），最後一行 "RESULT PASS" 或 "RESULT FAIL"
 */
#include <stdio.h>
#include "xil_io.h"
#include "xil_cache.h"
#include "xil_exception.h"
#include "xscugic.h"
#include "xtime_l.h"
#include "xparameters.h"

#define STEREO_BASE   0x43C00000u
#define STEREO_IRQ_ID 61u

#define REG_CTRL      0x00u
#define REG_STATUS    0x04u
#define REG_INT_STAT  0x08u
#define REG_INT_EN    0x0Cu
#define REG_SRC_L     0x10u
#define REG_SRC_R     0x14u
#define REG_DST       0x18u
#define REG_WIDTH     0x1Cu
#define REG_HEIGHT    0x20u
#define REG_PARAM     0x24u
#define REG_CYCLES    0x28u
#define REG_RD_BURSTS 0x2Cu
#define REG_WR_BURSTS 0x30u
#define REG_IN_WAIT   0x34u
#define REG_OUT_BLK   0x38u

#define ST_BUSY     (1u << 0)
#define ST_DONE     (1u << 1)
#define ST_SYNC_ERR (1u << 2)
#define ST_AXI_ERR  (1u << 3)
#define ST_CFG_ERR  (1u << 4)
#define INT_DONE    (1u << 0)
#define INT_ERR     (1u << 1)

/* DDR 配置（每區 1 MB，夠放 1280x720；位址 256 B 對齊） */
#define SRC_L_ADDR  0x10000000u
#define SRC_R_ADDR  0x10100000u
#define DST_ADDR    0x10200000u
#define EXP_ADDR    0x10300000u
#define PARAM_ADDR  0x10400000u
#define PARAM_MAGIC 0x53544552u

#define TIMEOUT_US  1000000u

static XScuGic gic;
static volatile u32 irq_count;
static volatile u32 irq_status;

static inline u32 rd(u32 off) { return Xil_In32(STEREO_BASE + off); }
static inline void wr(u32 off, u32 v) { Xil_Out32(STEREO_BASE + off, v); }

static void stereo_isr(void *ref)
{
	u32 s = rd(REG_INT_STAT);
	(void)ref;
	wr(REG_INT_STAT, s);          /* W1C；irq 是 level，先清再離開 */
	irq_status |= s;
	irq_count++;
}

static int gic_init(void)
{
	XScuGic_Config *cfg = XScuGic_LookupConfig(XPAR_SCUGIC_SINGLE_DEVICE_ID);
	if (cfg == NULL || XScuGic_CfgInitialize(&gic, cfg, cfg->CpuBaseAddress) != XST_SUCCESS)
		return -1;
	Xil_ExceptionInit();
	Xil_ExceptionRegisterHandler(XIL_EXCEPTION_ID_INT,
		(Xil_ExceptionHandler)XScuGic_InterruptHandler, &gic);
	XScuGic_SetPriorityTriggerType(&gic, STEREO_IRQ_ID, 0xA0, 0x1);   /* level high */
	if (XScuGic_Connect(&gic, STEREO_IRQ_ID, stereo_isr, NULL) != XST_SUCCESS)
		return -1;
	XScuGic_Enable(&gic, STEREO_IRQ_ID);
	Xil_ExceptionEnable();
	return 0;
}

static u32 us_since(XTime t0)
{
	XTime t1;
	XTime_GetTime(&t1);
	return (u32)((t1 - t0) * 1000000ull / COUNTS_PER_SECOND);
}

/* 啟動一次並等中斷；回傳 INT_STATUS 累積值，逾時回傳 0 */
static u32 run_once(u32 w, u32 h, u32 *wall_us)
{
	XTime t0;
	irq_count = 0;
	irq_status = 0;
	wr(REG_SRC_L, SRC_L_ADDR);
	wr(REG_SRC_R, SRC_R_ADDR);
	wr(REG_DST, DST_ADDR);
	wr(REG_WIDTH, w);
	wr(REG_HEIGHT, h);
	wr(REG_INT_EN, INT_DONE | INT_ERR);
	XTime_GetTime(&t0);
	wr(REG_CTRL, 1);
	while (irq_count == 0 && us_since(t0) < TIMEOUT_US)
		;
	*wall_us = us_since(t0);
	return irq_count ? irq_status : 0;
}

static u32 compare(u32 w, u32 n)
{
	const u8 *got = (const u8 *)DST_ADDR, *exp = (const u8 *)EXP_ADDR;
	u32 i, bad = 0;
	Xil_DCacheInvalidateRange(DST_ADDR, (n + 63) & ~63u);
	for (i = 0; i < n; i++) {
		if (got[i] != exp[i]) {
			if (bad < 8)
				xil_printf("  mismatch (x=%d, y=%d) got %d exp %d\r\n",
					i % w, i / w, got[i], exp[i]);
			bad++;
		}
	}
	/* 影像之後的 byte 不應被寫到（WSTRB） */
	for (i = n; i < ((n + 7) & ~7u) + 8; i++)
		if (got[i] != 0xA5) {
			xil_printf("  overwrite past end at +%d: 0x%02x\r\n", i, got[i]);
			bad++;
		}
	return bad;
}

static void fill_dst(u32 n)
{
	u8 *p = (u8 *)DST_ADDR;
	u32 i;
	for (i = 0; i < n + 64; i++)
		p[i] = 0xA5;
	Xil_DCacheFlushRange(DST_ADDR, n + 64);
}

int main(void)
{
	u32 *prm = (u32 *)PARAM_ADDR;
	u32 w, h, runs, n, r, fail = 0;

	Xil_DCacheFlush();      /* JTAG 載入的資料可能還在 cache */
	xil_printf("\r\n=== stereo_ip board test ===\r\n");
	if (prm[0] != PARAM_MAGIC) {
		xil_printf("no parameters at 0x%08x\r\nRESULT FAIL\r\n", PARAM_ADDR);
		return 1;
	}
	w = prm[1]; h = prm[2]; runs = prm[3];
	n = w * h;
	xil_printf("image %d x %d, runs %d, PARAM reg 0x%08x (D=%d, MAX_W=%d)\r\n",
		w, h, runs, rd(REG_PARAM), rd(REG_PARAM) & 0xFFFF, rd(REG_PARAM) >> 16);
	if (gic_init() != 0) {
		xil_printf("GIC init failed\r\nRESULT FAIL\r\n");
		return 1;
	}

	for (r = 1; r <= runs; r++) {
		u32 wall, st, ints, bad, cyc;
		fill_dst(n);
		ints = run_once(w, h, &wall);
		st = rd(REG_STATUS);
		cyc = rd(REG_CYCLES);
		xil_printf("run %d: irq %s INT 0x%x STATUS 0x%02x, wall %d us\r\n",
			r, ints ? "ok" : "TIMEOUT", ints, st, wall);
		xil_printf("  CYCLES %d (%d.%03d clk/px)  RD_BURSTS %d  WR_BURSTS %d  IN_WAIT %d  OUT_BLOCKED %d\r\n",
			cyc, cyc / n, (u32)((u64)(cyc % n) * 1000 / n),
			rd(REG_RD_BURSTS), rd(REG_WR_BURSTS), rd(REG_IN_WAIT), rd(REG_OUT_BLK));
		bad = compare(w, n);
		xil_printf("  compare: %d / %d pixels differ\r\n", bad, n);
		if (ints != INT_DONE || (st & (ST_BUSY | ST_SYNC_ERR | ST_AXI_ERR | ST_CFG_ERR)) ||
		    !(st & ST_DONE) || bad)
			fail = 1;
	}

	/* 錯誤路徑：寬 4 不合法 → CFG_ERR、ERR 中斷，DDR 不動 */
	{
		u32 wall, st, ints, bad;
		fill_dst(n);
		ints = run_once(4, h, &wall);
		st = rd(REG_STATUS);
		Xil_DCacheInvalidateRange(DST_ADDR, n + 64);
		bad = 0;
		for (r = 0; r < n + 64; r++)
			if (((u8 *)DST_ADDR)[r] != 0xA5)
				bad++;
		xil_printf("cfg-error test: INT 0x%x STATUS 0x%02x, DDR bytes changed %d\r\n", ints, st, bad);
		if (ints != INT_ERR || !(st & ST_CFG_ERR) || (st & ST_BUSY) || bad)
			fail = 1;
	}

	/* 再跑一次正常影像，確認錯誤之後能恢復；留下結果給 PC 讀回 */
	{
		u32 wall, st, ints, bad;
		fill_dst(n);
		ints = run_once(w, h, &wall);
		st = rd(REG_STATUS);
		bad = compare(w, n);
		xil_printf("recover run: INT 0x%x STATUS 0x%02x, %d pixels differ, wall %d us\r\n",
			ints, st, bad, wall);
		if (ints != INT_DONE || (st & (ST_CFG_ERR | ST_AXI_ERR)) || bad)
			fail = 1;
	}

	xil_printf("RESULT %s\r\n", fail ? "FAIL" : "PASS");
	return 0;
}
