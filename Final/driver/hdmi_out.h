/*
 * hdmi_out.h - HDMI 顯示（axi_vdma → v_axi4s_vid_out → rgb2dvi，800 × 600 @ 60）
 *
 * 畫面緩衝區在 DDR 0x3F000000（device tree 以 reserved-memory 保留 16 MB，Linux 不會配置），每像素 3 byte，
 * 記憶體順序 G、B、R（AXI4-Stream video RGB：tdata[7:0] = G、[15:8] = B、[23:16] = R）。
 * VDMA 暫存器 0x43000000。兩者都以 /dev/mem 存取，不需要核心驅動程式。
 */
#ifndef HDMI_OUT_H
#define HDMI_OUT_H

#include <stdint.h>

#define HDMI_W        800
#define HDMI_H        600
#define HDMI_FB_PHYS  0x3F000000u
#define HDMI_VDMA     0x43000000u

struct hdmi {
	int fd;
	volatile uint32_t *vdma;
	uint8_t *fb;               /* /dev/mem（O_SYNC）對應，write-combine：不經 cache，但連續寫入會合併成 burst */
	uint8_t *shadow;           /* 先在一般記憶體組好畫面，再整塊複製 */
};

struct hdmi_view {
	const uint8_t *left, *right, *disp;     /* w × h；disp 為 0 ~ 127 */
	const uint8_t *checked;                 /* 左右一致性檢查後的視差（0 = 無效）；NULL = 沒做 */
	const uint8_t *refined;                 /* refine.c 補洞、修邊後的視差；NULL = 沒做，改顯示中值濾波 */
	unsigned w, h, roi_w, roi_h;
	double z_m, d_px, inlier, fps, hw_ms;   /* z_m ≤ 0：無有效距離 */
	double lr_keep;                         /* 通過左右一致性檢查的比例（hw_lr 時為有效像素比例） */
	int hw_lr;                              /* 1 = disp 已由 stereo_ip 做完唯一性與左右一致性檢查，右下改顯示色階 */
	double fb_m;                            /* f × B（像素 × m），色階標距離用；≤ 0 只標視差 */
	int align;                              /* 開機自動對齊：0 = 沒做、1 = 已修正、-1 = 不需修正或特徵點不足 */
	double align_px, align_res, align_zoom; /* 對齊前量到的列差、修正後殘差（像素）、裁黑邊的放大倍率 */
};

/* dmax：色階上限，視差 1 ~ dmax 對應藍（遠）~ 紅（近），超過 dmax 一律為最深的紅 */
int hdmi_open(struct hdmi *o, unsigned dmax);
void hdmi_draw(struct hdmi *o, const struct hdmi_view *v);
void hdmi_close(struct hdmi *o);

#endif
