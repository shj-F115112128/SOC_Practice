/*
 * autoalign.h - 開機自動對齊：用場景特徵點量測左右校正後影像的列差，修正右圖校正查表（不需棋盤格）
 *
 * 運送或碰撞會使兩台相機的相對角度改變幾個像素的列差，比對品質大幅下降。
 * 本模組在板子上（不需 OpenCV）完成 calib/realign.py 的工作：
 *   1. 左圖找角點（Shi-Tomasi 最小特徵值，每 16 x 16 格取最強一個）
 *   2. 每個角點以 11 x 11 去平均 SAD 在右圖搜尋：水平 d = 0 ~ dmax、垂直 ±ALIGN_DY 列；
 *      最佳值需明顯優於次佳（排除鄰近 ±1 的位置），垂直方向以拋物線求次像素列差 dy = yR − yL
 *   3. 多對影像的 (x, y, dy) 以 RANSAC 擬合 dy = a·x + b·y + c（a：相對旋轉、b：垂直縮放、c：上下平移）
 *   4. 右圖新查表：校正後 (x, y) 改取原查表 (x, y + dy(x, y)) 的位置（列方向線性內插後重新編碼成 SRM2）
 * 只修正上下方向（影響比對品質）；基線與左右轉向不由影像決定，相機固定在同一支架上時不會改變。
 */
#ifndef AUTOALIGN_H
#define AUTOALIGN_H

#include <stdint.h>

#define ALIGN_DY   8           /* 垂直搜尋範圍 ±ALIGN_DY 列 */
#define ALIGN_MAXP 4096        /* 累積的特徵點上限 */

struct align_pts {
	unsigned n;
	float x[ALIGN_MAXP], y[ALIGN_MAXP], dy[ALIGN_MAXP];
};

/* 一對校正後灰階影像（w × h）加入特徵點列差；回傳本次加入的點數 */
int align_collect(struct align_pts *p, const uint8_t *L, const uint8_t *R, unsigned w, unsigned h, unsigned dmax);

/*
 * RANSAC 擬合 dy = c[0]·x + c[1]·y + c[2]；回傳 inlier 數（< 0 = 點數不足）。
 * med_before：所有點 |dy| 的中位數；med_after：inlier 套用模型後殘差 |dy − fit| 的中位數
 */
int align_fit(const struct align_pts *p, double c[3], double *med_before, double *med_after);

/* SRM2 查表（原圖序號格式，w × h）依 c 修正：new(x, y) = old(x, y + dy(x, y)) */
void align_apply(uint32_t *srm, unsigned w, unsigned h, const double c[3]);

/*
 * 裁掉黑邊：找最小放大倍率 s（以影像中心放大，兩張圖同一倍率），使左右校正後影像的每個像素都在相機視野內，
 * 兩個查表改為 new(x, y) = old(cx + (x − cx) / s, cy + (y − cy) / s)。焦距（像素）隨之變為 f · s。
 * 回傳 s（1 = 原本就沒有黑邊；找不到 ≤ smax 的倍率時不修改並回傳 0）
 */
double align_crop(uint32_t *srm_l, uint32_t *srm_r, unsigned w, unsigned h, double smax);

#endif
