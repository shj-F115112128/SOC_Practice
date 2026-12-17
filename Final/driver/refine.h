/*
 * refine.h - 視差圖後處理：時間濾波、去雜點、補洞、依左影像的亮度邊緣修正輪廓
 *
 * 輸入是左右一致性檢查後的視差（0 = 無效）與校正後的左影像，輸出每個像素都有值，供顯示使用。
 * 補上的值是由周圍推測的，不是量測值；距離計算仍使用一致性檢查後的視差。
 */
#ifndef REFINE_H
#define REFINE_H

#include <stdint.h>

struct refine;

/* 影像至少 32 x 32；失敗回傳 NULL */
struct refine *refine_new(unsigned w, unsigned h);
void refine_free(struct refine *r);
/* 連續影像依序呼叫（時間濾波會參考前面的結果）。disp、guide、out 都是 w x h，視差 0 ~ 127；投票以 2 條 thread 執行 */
void refine_run(struct refine *r, const uint8_t *disp, const uint8_t *guide, uint8_t *out);

#endif
