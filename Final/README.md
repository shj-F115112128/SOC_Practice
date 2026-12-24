# 期末專案：雙眼立體視覺深度估測加速器

以 FPGA 加速**立體匹配**（stereo matching）：由左右兩張影像求出每個像素的視差，再換算成距離。
平台為 Zybo Z7-20（Zynq-7000, XC7Z020），開發環境 Vivado 2018.2，Linux 4.9。

| 名詞 | 說明 |
|---|---|
| 立體匹配（stereo matching） | 替左圖的每個像素，在右圖找出同一個點的位置 |
| 視差 d（disparity） | 同一個點在左、右圖的水平位置差，單位為像素；越大表示越近 |
| D | 每個像素比對的候選位置數，固定為 128，因此 d = 0 ~ 127 |
| 視差圖（disparity map） | 每個像素的視差組成的影像；本文以紅橘色表示近、藍色表示遠 |
| 9 × 9 cost aggregation | 將周圍 9 × 9 個像素的 Hamming distance 加總後再比較，降低雜訊影響 |
| 左右一致性檢查（left-right check） | 分別以左圖、右圖為基準求視差，兩者相差超過 1 者視為無效（輸出 0）；本專案由同一組 Hamming distance 同時求出 |
| Tsukuba、Teddy、Cones | Middlebury 的三組測試影像：石膏頭像與檯燈、泰迪熊與屋頂模型、彩色圓錐 |
| 正確視差（ground truth） | 資料集提供的標準答案，用於計算錯誤率 |
| 錯誤像素（bad pixel） | 與正確視差相差超過 1 像素的像素 |
| 參考模型（golden model） | 以 Python 撰寫、定義正確輸出的程式，硬體結果須與其逐像素相同 |
| NEON | ARM 的 SIMD 指令集，一個指令同時處理多筆資料 |

| 成果 | 數值 |
|---|---|
| 速度（Teddy 450 × 375，D = 128） | FPGA 1.24 ms；ARM 一般 C 862.9 ms（**約 700 倍**）、ARM NEON 最佳化 127.4 ms（**約 100 倍**） |
| 正確性 | Tsukuba、Teddy、Cones 上板結果與參考模型**逐像素相同** |
| 匹配品質（Teddy，D = 128） | 9 × 9 cost aggregation 使錯誤像素由 56.1 % 降為 **17.5 %**，處理時間只增加 1 % |
| 即時系統 | 兩台 USB 攝影機 320 × 240，FPGA 完成影像校正、立體匹配、可信度檢查與左右一致性檢查（每對 frame 1.9 ms），系統每對 frame 約 33 ms（受攝影機 30 fps 限制），HDMI 顯示視差圖與距離；開機自動執行 |
| 資源（整個系統，含 HDMI） | LUT 58.9 %、FF 29.2 %、BRAM 72.1 %、DSP 4.1 % |

![Teddy 視差結果](result/teddy_result.png)

Teddy 影像 [[2]](#ref-2)，上排為輸入與正確視差，下排為計算結果；下排左、中與 FPGA 輸出逐像素相同，右圖再將未通過左右一致性檢查的像素設為無效。

**目錄**：[1 規格](#1-規格specifications)｜[2 分析](#2-分析analysis)｜[3 設計](#3-設計design)｜[4 程式碼](#4-程式碼code)｜[5 驗證](#5-驗證verification)｜[參考資料](#參考資料)

---

## 1. 規格（Specifications）

### 1.1 問題定義

| 名詞 | 說明 |
|---|---|
| 焦距 f、基線 B（baseline） | 鏡頭焦距（以像素表示）、兩台相機的間距，用於將視差換算為距離 |

物體越近，視差越大，**距離 Z = f × B / d** [[4]](#ref-4)。換算距離只需一次除法，困難在於求出 d：
必須替左圖每個像素，在右圖找出同一個點的位置。這個步驟（立體匹配）是本專案的**加速對象**。

### 1.2 功能與效能規格

| 名詞 | 說明 |
|---|---|
| 相機校正（calibration） | 以棋盤格影像求出鏡頭參數與兩台相機的相對位置，並產生校正查表 `rect.bin` |
| 影像校正（rectification） | 依校正查表修正鏡頭變形並對齊左右影像，使同一個點落在同一列，只需水平搜尋 |
| 校正查表（Rectification Lookup Table） | 記錄每個輸出像素要取原圖的哪個位置（整數座標 + 1/16 像素的小數），左右各一份，檔名 `rect.bin` |
| clk / 像素 | 平均處理一個像素所需的時脈數，1.0 表示每個時脈完成一個 |
| UVC | USB 攝影機的標準協定 |

| 編號 | 項目 | 規格 |
|---|---|---|
| F1 | 立體匹配 | 輸入 8-bit 灰階左右影像，輸出每個像素的視差（0 ~ 127）；可開啟 9 × 9 cost aggregation、可信度檢查（唯一性、低紋理）、左右一致性檢查、DLIM 搜尋上限（Disparity Limit / Maximum Disparity） |
| F1a | 影像校正 | 硬體依校正查表對未校正的左右影像做影像校正（雙線性內插），再進行立體匹配 |
| F2 | AXI Master | 硬體自行從 DDR 讀取左右影像、寫回視差圖 |
| F3 | AXI Slave | CPU 設定位址與寬高、啟動、讀取狀態；完成或錯誤時發出中斷 |
| F4 | Linux 驅動程式 | `/dev/stereo`：配置 DMA 緩衝區、啟動硬體、等待中斷 |
| F5 | 攝影機輸入 | 兩台 USB 攝影機（UVC）連續擷取，取亮度（Luminance Extraction，灰階 Y）後送入硬體 |
| F6 | 距離輸出 | 由視差換算距離，與視差圖一起由 HDMI 顯示 |
| F7 | 開機自動執行 | 開機後自動載入 bitstream 與驅動程式，執行開機自動對齊（以場景特徵修正左右影像的上下偏差，不需棋盤格）後開始顯示 |
| P1 | 正確性 | 與參考模型逐像素相同 |
| P2 | 處理速度 | ≤ 1.05 clk / 像素 |
| P3 | 時脈 | 150 MHz，最差時序餘裕（worst negative slack, WNS）≥ 0 |
| P4 | 即時性 | 640 × 360、30 fps：每對 frame ≤ 33 ms |
| P5 | 影像大小 | 寬 5 ~ 1280、高 ≥ 5 像素，執行時設定，一張最多 1 MB；開啟 cost aggregation 時寬 ≤ 512，影像校正時寬 ≤ 640 且為 8 的倍數，左右一致性檢查時寬 ≥ 192 |
| P6 | 距離準確度（accuracy） | 0.4 ~ 2 m，與捲尺值的平均誤差 ≤ 2 %（目標） |

### 1.3 介面

| 介面 | 規格 |
|---|---|
| AXI4-Lite Slave [[6]](#ref-6) | 32 bit，經 M_AXI_GP0，位址 0x43C00000 |
| AXI4 Master [[6]](#ref-6) | 64 bit，經 S_AXI_HP0 存取 DDR，影像起始位址 256 B 對齊 |
| 中斷 | 高準位觸發（level-high），IRQ_F2P[0]（GIC ID 61） |
| 運算核心 | AXI4-Stream [[7]](#ref-7)：輸入左右像素各 8 bit，輸出視差 8 bit |

---

## 2. 分析（Analysis）

### 2.1 運算量、Profiling 與軟硬體分工

| 名詞 | 說明 |
|---|---|
| Census 特徵碼 | 將像素與周圍 24 個鄰居比較亮暗，得到的 24-bit 編碼 |
| Hamming distance | 左右兩個特徵碼中不同的位元數，即本專案的匹配代價（cost），越小越相似 |
| C(d) | 視差為 d 時的 Hamming distance：左圖 (x, y) 與右圖 (x − d, y) 特徵碼比較，d = 0 ~ 127；開啟 9 × 9 cost aggregation 時為周圍 81 個像素的加總 |
| WTA（winner-take-all） | 從 128 個候選位置中選出 Hamming distance（開啟 cost aggregation 時為 9 × 9 加總）最小者 |
| ROI（Region of Interest） | 畫面中央的方框（影像寬、高各 1/4），距離只由框內的視差計算 |
| V4L2 | Linux 的影像擷取介面 |
| VDMA、rgb2dvi | 從 DDR 連續讀出畫面的 IP、將 RGB 轉為 HDMI 訊號（TMDS）的 IP |

640 × 360 一對 frame 需 230,400 × 128 = 2,949 萬次比對，30 fps 為**每秒 8.8 億次**。

**Profiling：立體匹配內部**　[`driver/stereo_prof.c`](driver/stereo_prof.c) 在 ARM（單執行緒，`-O2`）逐步計時，Teddy 450 × 375：

| 步驟 | 一般 C | NEON | 對應硬體 |
|---|---|---|---|
| Census | 126.5 ms（7.1 %） | 12.2 ms（2.4 %） | `census5x5` ×2 |
| Hamming | 700.8 ms（39.3 %） | 49.5 ms（9.6 %） | `hamming24` ×128 |
| 9 × 9 cost aggregation | 746.3 ms（41.9 %） | 329.0 ms（64.0 %） | `cost_aggr9` |
| WTA | 209.1 ms（11.7 %） | 123.3 ms（24.0 %） | `wta` |
| 合計 | 1,782.6 ms | 513.9 ms | **1.20 ms**（1,485 倍、428 倍） |
| 合計（no aggregation） | 996.7 ms | 127.4 ms | **1.19 ms**（838 倍、107 倍） |

Hamming、cost aggregation、WTA 對每個像素重複 128 次，佔一般 C 時間的 93 %，是主要加速對象；硬體將 128 份平行展開，四個步驟以管線同時進行。
（為分開計時，本程式先把 Hamming distance 寫入記憶體，no aggregation 時比邊算邊比較的 `stereo_app -s`（862.9 ms）慢。）

**Profiling：整個系統**　320 × 240、一對 frame（開機自動執行的設定：影像校正、9 × 9 cost aggregation、可信度檢查、左右一致性檢查）：

| 步驟 | 匹配用一般 C | 匹配用 NEON | 本專案 | 本專案的執行者 |
|---|---|---|---|---|
| 取亮度、複製到 DMA 緩衝區 | 1.8 ms | 1.8 ms | 1.8 ms | ARM |
| 影像校正 ×2 | 8.6 ms | 8.6 ms | **1.34 ms** | FPGA |
| 立體匹配、可信度檢查、左右一致性檢查 | 1,573 ms | 438 ms | **0.56 ms** | FPGA |
| 讀回校正後影像與視差圖、距離 | 0.1 ms（不需讀回） | 0.1 ms | 2.1 ms | ARM |
| 畫面合成（顯示 thread） | 8.0 ms | 8.0 ms | 8.0 ms | ARM |

本專案欄為板子實測，前兩欄的匹配時間由各步驟時間組合而成（左右各匹配一次）。即使使用 NEON，匹配仍超過畫格週期 33.3 ms 的 10 倍；
改用 FPGA 後主迴圈每對 frame 約 7.1 ms，畫面合成由另一個 CPU 核心執行，系統每對 frame 約 33 ms（受攝影機 30 fps 限制）。

**軟硬體分工**（[`driver/stereo_cam.c`](driver/stereo_cam.c)）

| 步驟 | 執行者 | 做法 | 分工理由 |
|---|---|---|---|
| 擷取、配對、取亮度 | ARM | 依時間戳配對，相差超過半個畫格週期即不採用；YUYV 取 Y | 需要 USB 與 V4L2 驅動程式，流程控制多、運算少 |
| 開機自動對齊（[`autoalign.c`](driver/autoalign.c)） | ARM | 角點 + 區塊比對量測左右列差，RANSAC 擬合後修正右圖的校正查表 | 只在開機時執行一次，流程複雜、不需即時 |
| 影像校正 | **FPGA（`rect_unit`）** | 依相機校正 [[9]](#ref-9) 產生的校正查表（[`calib/`](calib/)），雙線性內插，每 clk 一個像素 | 每像素固定 4 點內插，原本佔 ARM 8.6 ms |
| 立體匹配（含 9 × 9 cost aggregation、可信度檢查、左右一致性檢查） | **FPGA（`stereo_core`）** | 一次執行同時求左、右基準視差並檢查 | 每像素重複 128 次、規則固定、只用整數加法與比較，可完全平行 |
| 距離 | ARM | 取 ROI 內視差的主要峰值換算 Z | 運算量小 |
| 畫面合成（[`hdmi_out.c`](driver/hdmi_out.c)） | ARM | 左右影像、視差圖、距離文字寫入畫面緩衝區 | 版面常調整，軟體修改容易 |
| HDMI 輸出 | FPGA | DDR → VDMA → rgb2dvi，800 × 600 @ 60 Hz | 像素時脈固定為 40 MHz，不可中斷 |

### 2.2 Breakdown

![系統_Breakdown](Final_diagram/系統_Breakdown.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_Breakdown.drawio.png)

<details>
<summary><code>stereo_ip</code> 內部的 Breakdown</summary>

![Breakdown](Final_diagram/Breakdown.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/Breakdown.drawio.png)

</details>

### 2.3 演算法

各步驟只用比較器與加法器，不需乘法器，適合硬體實作 [[5]](#ref-5)。逐位元定義見參考模型 [`model/stereo_golden.py`](model/stereo_golden.py)。

| 步驟 | 計算 | 例子 |
|---|---|---|
| 1. Census 轉換 [[3]](#ref-3) | 5 × 5 視窗的 24 個鄰居依序與中心比較，較暗記 1，否則記 0 | 中心 100，第一列 90、120、100、80、130 → 1 0 0 1 0 |
| 2. Hamming distance | C(d) = 左圖 (x, y) 與右圖 (x − d, y) 特徵碼的 Hamming distance，d = 0 ~ 127 | 0x926912 XOR 0x926B12 = 0x000200 → C(d) = 1 |
| 3. 9 × 9 cost aggregation（可開關） | 對每個 d，加總周圍 9 × 9 個像素的 C(d) | 81 個 Hamming distance 相加，雜訊互相抵消 |
| 4. WTA | 取 C(d)（開啟 cost aggregation 時為 9 × 9 加總）最小的 d，同分取較小者 | d = 0 ~ 7 的 C(d) 為 12、10、7、1、6、1、9、11 → d = 3 |
| 5. 可信度檢查（可開關） | c1 = 最小的 C(d)，c2 = 與最佳 d 相差 ≥ 2 的 d 中最小的 C(d)；唯一性：(c2 − c1) × 64 < c1 × U，低紋理：c2 − c1 < X，任一成立即無效（輸出 0） | 上例最小為 d = 3（c1 = 1）；排除 d = 3 及相鄰的 d = 2、4 後，最小為 d = 5（c2 = 1）。c2 − c1 = 0，兩個不相鄰的位置一樣好，無法判斷 → 無效（輸出 0） |
| 6. 左右一致性檢查（可開關） | 左圖 x 求得視差 dL，指向右圖 x − dL；再由右圖該點反向找左圖，得到視差 dR（重用已算的 Hamming distance，不需另外計算）。dL 與 dR 相差 > 1 表示兩邊答案不一致（多為遮擋或誤配）→ 無效（輸出 0） | 左圖 x = 100、dL = 20 → 右圖 80；右圖 80 的 dR = 20 或 19 → 保留；dR = 35 → 無效 |

影像先經影像校正：輸出像素 (x, y) 依校正查表取原圖 (x0 + fx/16, y0 + fy/16) 的 4 個鄰點做雙線性內插。
Census 只記錄亮暗關係，左右相機曝光不同時仍可比對。四周 2 個像素無法取完整視窗，視差無效（輸出 0）。
本專案為稠密（dense）做法，**每個像素都計算並比對特徵碼**；稀疏（sparse）做法只比對數百至數千個特徵點，CPU 即可處理，但只有這些點有深度。

**各步驟公式**（x、y 為像素座標，影像寬 W、高 H，d = 0 ~ 127；C(x, y, d) 即上表的 C(d)，寫出像素位置；[·] 條件成立為 1，否則為 0）

影像校正：校正查表給每個輸出像素原圖左上鄰點 (x0, y0) 與小數 fx、fy（× 16，0 ~ 15），p00、p10、p01、p11 為原圖 (x0, y0)、(x0 + 1, y0)、(x0, y0 + 1)、(x0 + 1, y0 + 1)：

```math
I(x, y) = \left\lfloor \frac{\big(p_{00}(16 - f_x) + p_{10} f_x\big)(16 - f_y) + \big(p_{01}(16 - f_x) + p_{11} f_x\big) f_y + 128}{256} \right\rfloor
```

1\. Census 轉換：24 個鄰居 $(i_k, j_k)$ 由上到下、由左到右排列（略過中心），只在 2 ≤ x ≤ W − 3、2 ≤ y ≤ H − 3 計算，其餘為 0：

```math
C_L(x, y) = \sum_{k=0}^{23} 2^{23-k} \, \big[\, I_L(x + i_k,\ y + j_k) < I_L(x, y) \,\big], \qquad (i_k, j_k) \in \{-2, \dots, 2\}^2 \setminus \{(0, 0)\}
```

右圖 $C_R$ 同理。

2\. Hamming distance：右圖沒有對應像素，或 d 超過 DLIM 搜尋上限（DLIM ≠ 0）時設為 31，大於任何有效值（最大 24）：

```math
C(x, y, d) =
\begin{cases}
\mathrm{popcount}\big(C_L(x, y) \oplus C_R(x - d, y)\big) & x - d \ge 2 \ \text{and} \ (\mathrm{DLIM} = 0 \ \text{or} \ d \le \mathrm{DLIM}) \\
31 & \text{otherwise}
\end{cases}
```

3\. 9 × 9 cost aggregation：四周 2 個像素（Census 無效）與影像外的 C 視為 0，記為 $C'$；關閉 cost aggregation 時 A = C：

```math
A(x, y, d) = \sum_{j=-4}^{4} \sum_{i=-4}^{4} C'(x + i,\ y + j,\ d)
```

硬體先直向、再橫向滑動加總，每個 d 每個像素只需 8 次加法 + 1 加 1 減（[`rtl/cost_aggr9.vhd`](rtl/cost_aggr9.vhd)）：

```math
V(x, y, d) = \sum_{j=-4}^{4} C'(x,\ y + j,\ d), \qquad A(x, y, d) = A(x - 1, y, d) + V(x + 4, y, d) - V(x - 5, y, d)
```

4\. WTA：取 A 最小的 d，同分取較小者：

```math
d_L(x, y) = \min \Big\{\, d \ :\ A(x, y, d) = \min_{k} A(x, y, k) \,\Big\}
```

5\. 可信度檢查（唯一性、低紋理）：

```math
c_1 = A(x, y, d_L), \qquad c_2 = \min_{|d - d_L| \ge 2} A(x, y, d)
```

```math
\text{invalid} \iff (c_2 - c_1) \times 64 < c_1 \times U \ \ \text{or} \ \ c_2 - c_1 < X
```

6\. 左右一致性檢查：右圖 $x_r$ 的視差 $d_R$ 由同一份 A 求得（同分取較小者），左圖指向的右圖位置 $x_r = x - d_L$：

```math
d_R(x_r, y) = \arg\min_{d \,:\, x_r + d \,\le\, W - 3} A(x_r + d,\ y,\ d)
```

```math
\text{invalid} \iff d_L = 0 \ \ \text{or} \ \ x_r < 2 \ \ \text{or} \ \ \big|\, d_R(x_r, y) - d_L \,\big| > 1
```

輸出：任一檢查判定無效，或位於四周 2 個像素時輸出 0，否則輸出 $d_L$；距離 Z = f × B / $d_L$（見 [2.5](#25-距離解析度與準確度)）。

### 2.4 匹配品質

| 名詞 | 說明 |
|---|---|
| DLIM 搜尋上限（Disparity Limit / Maximum Disparity） | 只比較 d = 0 ~ DLIM，超過的位置 Hamming distance 設為 31，不會被選中；0 表示不限制（d = 0 ~ 127）。場景沒有很近的物體時調小，可減少配錯，例：Cones 設 47。D = 128 為合成時固定的硬體規格，DLIM 於執行時設定 |
| 遮蔽區（occlusion） | 只有一台相機看得到的區域，沒有對應點可找 |
| Middlebury | 公開的立體視覺資料集，提供左右影像與正確視差 [[1]](#ref-1)[[2]](#ref-2) |

錯誤像素比例（越低越好），每格為「no aggregation → 9 × 9 cost aggregation」：

| 影像 | 較小的 D | D = 128 |
|---|---|---|
| Tsukuba 384 × 288 | D = 16：41.4 % → 12.1 % | 53.9 % → 14.3 % |
| Teddy 450 × 375 | D = 64：53.5 % → 17.3 % | 56.1 % → 17.5 % |
| Cones 450 × 375 | D = 64：44.7 % → 14.4 % | 47.2 % → 14.7 % |

候選位置越多越容易配錯，因此場景沒有很近的物體時，可用搜尋上限 DLIM 縮小範圍。其餘錯誤集中在遮蔽區與無紋理區（如白牆）。

### 2.5 距離解析度與準確度

| 名詞 | 說明 |
|---|---|
| 解析度（resolution） | 視差相差 1 時對應的距離差，即能分辨的最小距離變化，約 Z² / (f × B) |
| 準確度（accuracy） | 量測值與真實距離（捲尺）的接近程度，以多次量測的平均誤差 ± 標準差表示：平均誤差反映相機校正 f、B 是否準確，標準差反映結果是否穩定 |
| 次像素內插（sub-pixel interpolation） | 估計小數視差，以提高距離解析度（本專案未實作） |

d 為整數，解析度為 Z² / (f × B)，有 ±0.5 像素的量化誤差，造成距離誤差 ΔZ ≈ 0.5 × Z² / (f × B) [[8]](#ref-8)，此為準確度的理論上限。以開機自動執行的設定計算（320 × 240、自動對齊裁黑邊後 f = 416 × 1.112 像素、B = 7.46 cm，f × B = 34.55 m·像素）：

| 距離 Z | 視差 d | 解析度 | 量化誤差 | 相對誤差 |
|---|---|---|---|---|
| 0.5 m | 69.1 | 0.7 cm | ±0.4 cm | ±0.7 % |
| 1 m | 34.6 | 2.9 cm | ±1.4 cm | ±1.4 % |
| 2 m | 17.3 | 11.6 cm | ±5.8 cm | ±2.9 % |

整數視差在約 1.4 m 內可達 2 %；要在 2 m 達到規格 P6，需加大影像大小或加入次像素內插。

---

## 3. 設計（Design）

3.1 ~ 3.4 為整個系統的四張設計圖（Breakdown 見 [2.2](#22-breakdown)），各節可展開 `stereo_ip` 內部的設計圖（Breakdown、方塊圖含影像校正、cost aggregation 與兩項檢查，其餘為基本架構）。
圖檔在 [`Final_diagram/`](Final_diagram/)，`*.drawio.png` 可用 draw.io 編輯，AOV 為 [AoV-Studio](https://github.com/AIIAStudents/AoV-Studio) 專案。

### 3.1 方塊圖

| 名詞 | 說明 |
|---|---|
| PingPong 緩衝 | 兩個記憶體區塊（bank）輪流寫入與讀出，寫滿即交換 |

影像經 USB 進入 DDR，`stereo_ip` 由 HP0 讀入未校正影像與校正查表、寫回校正後影像與視差圖，VDMA 由 HP1 讀出畫面緩衝區。
淡紅虛線 ①～⑨ 為一對 frame 的資料路徑：每一段都經過 DDR，`stereo_ip` 自行由 HP0 讀寫，CPU 只經 GP0 寫入設定與 START。

![系統_方塊圖](Final_diagram/系統_方塊圖.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_%E6%96%B9%E5%A1%8A%E5%9C%96.drawio.png)

<details>
<summary><code>stereo_ip</code> 內部的方塊圖</summary>

![電路圖_方塊圖](Final_diagram/電路圖_方塊圖.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E9%9B%BB%E8%B7%AF%E5%9C%96_%E6%96%B9%E5%A1%8A%E5%9C%96.drawio.png)

</details>

<details>
<summary>Vivado Block Design（<code>vivado/build_bd_hdmi.tcl</code> 產生）</summary>

![Vivado Block Design](result/vivado/block_design.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/result/vivado/block_design.png)

`stereo` 為本專案的 `stereo_ip`（RTL 模組），其餘為 Xilinx / Digilent IP。

</details>

| `stereo_ip` 模組 | 功能 |
|---|---|
| [`stereo_regs`](rtl/stereo_regs.vhd) | AXI4-Lite 暫存器、中斷 |
| [`ddr_reader`](rtl/ddr_reader.vhd) | AXI4 讀取 Master，左右圖（影像校正時為未校正影像與校正查表）輪流，每次一個 burst（32 word = 256 像素） |
| [`rect_unit`](rtl/rect_unit.vhd) | 影像校正：未校正影像的列快取 64 列，依奇偶分 4 個 bank，雙線性的 4 個鄰點同一 clk 讀齊，每 clk 輸出一個像素 |
| [`pingpong_buf`](rtl/pingpong_buf.vhd) ×3 | 左圖、右圖、輸出各一，吸收 DDR 延遲 |
| [`stereo_core`](rtl/stereo_core.vhd) | 運算核心：立體匹配管線，128 個 Hamming distance 同時計算，每 clk 一個像素；以同一組 Hamming distance 求右圖視差做左右一致性檢查 |
| [`ddr_writer`](rtl/ddr_writer.vhd) | AXI4 寫入 Master，最後一個 word 以 WSTRB 只寫有效 byte |
| [`stereo_ip`](rtl/stereo_ip.vhd) | 頂層，含階段控制（影像校正左 → 影像校正右 → 立體匹配）、word 與像素的拆裝（unpack / pack）、效能計數器 |

影像存放於 DDR，PL 只保留 4 列：1280 × 720 一張 7.4 Mbit，超過 XC7Z020 的 BRAM（約 4.9 Mbit）。

### 3.2 FSM

主迴圈負責量測，顯示由另一條 thread 執行，顯示較慢時不影響量測。開機時先執行開機自動對齊（ALIGN）。
`stereo_ip` 每次 START 依 RECT.EN 決定是否先對左右圖做影像校正，兩張共用一個 `rect_unit`，因此依序執行。

![系統_FSM](Final_diagram/系統_FSM.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_FSM.drawio.png)

<details>
<summary><code>stereo_ip</code> 內部的 FSM</summary>

![FSM](Final_diagram/FSM.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/FSM.drawio.png)

</details>

### 3.3 Timespec

板子實測時間（開機自動執行的設定）；START、BUSY、irq 的起點為示意。FPGA 一次 START 共 271,000 clk（1.90 ms）：影像校正 1.34 ms、立體匹配與可信度、左右一致性檢查 0.56 ms。

![系統_Timespec](Final_diagram/系統_Timespec.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_Timespec.drawio.png)

<details>
<summary><code>stereo_ip</code> 內部的 Timespec</summary>

寫入最後一個 burst：6 × 5 影像 = 30 byte = 4 word，最後一個 word 只有 6 byte 有效（WSTRB = 0x3F）；T6 時 wready = 0，資料保持不變。

![Timespec](Final_diagram/Timespec.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/Timespec.drawio.png)

</details>

### 3.4 AOV

| 名詞 | 說明 |
|---|---|
| line buffer | 以 BRAM 儲存前 4 列像素，組成 5 × 5 視窗 |

節點標示延遲 L 與啟動間隔 II，單位為 0.1 ms。II 為節點本身最短多久可以接下一對 frame：三個 FPGA 節點共用一次 START（1.90 ms），因此 II 皆為 19。
攝影機每 33.3 ms 一對（II = 333）是整個系統的瓶頸；取亮度、FPGA、距離在主迴圈依序執行，合計 7.1 ms，畫面合成 8.0 ms 由另一個核心執行。
L 為板子實測：影像校正左右各取實測 1.34 ms 的一半，讀回時間由主迴圈總時間推算。

![系統_AOV](Final_diagram/系統_AOV.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_AOV.png)

<details>
<summary><code>stereo_ip</code> 內部的 AOV</summary>

單位為 clk。圖為基本管線，共 14 clk；實際 RTL 在 WTA 前多一級暫存器、WTA 後加 2 級可信度檢查，共 17 clk。

![AOV](Final_diagram/AOV.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/AOV.png)

</details>

運算核心（`stereo_core`）管線（no aggregation 17 clk、開啟 cost aggregation 23 clk）：

| 管線級 | 延遲 |
|---|---|
| [`line_buffer5`](rtl/line_buffer5.vhd) ×2 → 5 × 5 視窗 | 2 clk |
| [`census5x5`](rtl/census5x5.vhd) ×2 | 1 clk |
| 右圖特徵碼延遲線（保存 x − 0 … x − 127） | 1 clk |
| [`hamming24`](rtl/hamming24.vhd) ×128 | 2 clk |
| [`cost_aggr9`](rtl/cost_aggr9.vhd)（可開關） | 6 clk |
| [`wta`](rtl/wta.vhd)（輸入暫存 + 7 層比較樹，同時求次小值 c2） | 8 clk |
| 可信度檢查 F1、F2（唯一性、低紋理） | 2 clk |
| FIFO + 輸出排序器（邊界補 0，依序輸出） | 1 clk |

`cost_aggr9` 以 BRAM 儲存前 8 列的 Hamming distance，每 clk 求出直向 9 列的和 V(x)；橫向以 A(x) = A(x − 1) + V(x) − V(x − 9) 更新，
每個 d 只需一次加法與一次減法，不必每次相加 81 個數。

左右一致性檢查與 WTA 同拍：右圖像素 x − k 目前的最佳 (Hamming distance, d) 存在 128 級暫存器 R(k)，每個新的 Hamming distance 只需與 R(k − 1) 比較一次，
收齊 128 個視差後寫入右視差 RAM（4 列）；檢查器再依序取出左視差比對。因此只需執行一次，不必將影像翻轉後再算一次。

### 3.5 暫存器

| 位址 | 名稱 | 存取 | 說明 |
|---|---|---|---|
| 0x00 | CTRL | W | bit 0 START |
| 0x04 | STATUS | R | bit 0 BUSY、1 DONE、2 SYNC_ERR、3 AXI_ERR、4 CFG_ERR |
| 0x08 | INT_STATUS | R / W1C | bit 0 DONE、1 ERR；寫 1 清除 |
| 0x0C | INT_ENABLE | R / W | bit 0 DONE、1 ERR |
| 0x10 / 0x14 / 0x18 | SRC_L / SRC_R / DST | R / W | 左圖、右圖、視差圖起始位址 |
| 0x1C / 0x20 | WIDTH / HEIGHT | R / W | 影像寬、高；不合規格時回報 CFG_ERR，不啟動 |
| 0x24 | PARAM | R | bit 15:0 = D、bit 31:16 = 最大寬度 |
| 0x28 ~ 0x38 | CYCLES、RD_BURSTS、WR_BURSTS、IN_WAIT、OUT_BLOCKED | R | 效能計數器：總 clk 數、讀 / 寫 burst 數、等待輸入 / 輸出受阻的 clk 數 |
| 0x3C | AGG | R / W | bit 16 = 開啟 cost aggregation、bit 30:24 = 搜尋上限 DLIM（0 = 不限制）；唯讀：bit 23:20 = 視窗 9、bit 15:0 = cost aggregation 最大寬度 512 |
| 0x40 | RECT | R / W | bit 0 EN = 先做影像校正再立體匹配、bit 1 MIRROR = 影像校正後左右翻轉；唯讀：bit 15:8 = 列快取 64、bit 31:16 = 校正最大寬度 640 |
| 0x44 ~ 0x50 | RAW_L / RAW_R / MAP_L / MAP_R | R / W | 未校正左右圖、左右校正查表起始位址；校正後的影像寫到 SRC_L、SRC_R |
| 0x54 | RECT_CYCLES | R | 效能計數器：影像校正（左右兩張）的 clk 數 |
| 0x58 | FILT | R / W | bit 5:0 = 唯一性比例 U / 64、bit 27:16 = 低紋理門檻 X（0 = 關閉）、bit 31 = 左右一致性檢查 |

### 3.6 軟體介面

**驅動程式 `/dev/stereo`**　流程：`open` → `mmap` → 寫入左右圖 → `ioctl(RUN)` → 讀出視差圖（[`stereo_app.c`](driver/stereo_app.c)）。

| API | 說明 |
|---|---|
| `mmap` | 對映左圖、右圖、視差圖緩衝區（各 1 MB），應用程式直接讀寫，不需複製到核心 |
| `ioctl(STEREO_IOC_INFO)` | 查詢 D、最大寬度、緩衝區大小 |
| `ioctl(STEREO_IOC_RUN)` | 輸入寬、高、逾時；啟動後睡眠，由中斷喚醒，回傳狀態與效能計數器。參數錯誤回 `EINVAL`，逾時回 `ETIMEDOUT` |

9 × 9 cost aggregation、搜尋上限 DLIM、可信度檢查與左右一致性檢查由應用程式直接寫 AGG、FILT 暫存器（[`stereo_agg.h`](driver/stereo_agg.h)），影像校正寫 RECT 與校正查表位址（[`stereo_rect.h`](driver/stereo_rect.h)）。

**HDMI 畫面上方的數值**

| 顯示 | 意義 |
|---|---|
| Z | ROI 內物體的距離 |
| D … PX | ROI 的視差（此處的 D 為量測值，不是候選位置數 128） |
| IN | ROI 內視差接近主要峰值的比例，越高表示距離越可信 |
| VALID | 有效像素比例：通過可信度檢查與左右一致性檢查的像素比例 |
| FPS、HW | 每秒處理幾對 frame（30 FPS 即每對 frame 約 33 ms）、每對 frame 從複製到 DMA 緩衝區到讀回結果的時間（含 FPGA 影像校正、立體匹配、可信度與左右一致性檢查） |
| ALIGN | 開機自動對齊：修正前的左右列差、修正後殘差（像素）、裁黑邊的放大倍率；OK 表示不需修正 |

畫面緩衝區位於 0x3F000000，需在 device tree 以 `reserved-memory` 保留 16 MB。

---

## 4. 程式碼（Code）

| 資料夾 | 內容 |
|---|---|
| [`rtl/`](rtl/)、[`sim/`](sim/) | VHDL 設計；testbench、AXI 記憶體模型、模擬腳本 |
| [`model/`](model/)、[`data/`](data/) | 參考模型與測試向量產生；Middlebury 影像、正確視差、參考模型輸出 |
| [`syn/`](syn/)、[`vivado/`](vivado/) | 合成腳本、Block Design |
| [`driver/`](driver/)、[`linux/`](linux/)、[`sw/`](sw/) | Linux 驅動程式與應用程式、UVC 驅動程式模組、bare-metal 上板測試 |
| [`boot/`](boot/) | 開機自動執行腳本 `autostart.sh` |
| [`calib/`](calib/) | 相機校正（棋盤格）、校正查表產生 |

參考模型與模擬（Vivado 2018.2，Python 3 + numpy、Pillow）：

```
python model/stereo_golden.py run teddy --aggr     # 參考模型
python sim/run_all.py                              # 全部 RTL 模擬；--quick 只跑單元測試與小影像
python model/rect_golden.py memimg sim/vectors 320 240   # 影像校正的參考模型與測試向量（run_rect.bat 會自動產生）
```

<details>
<summary>合成、bare-metal、Linux、雙攝影機 + HDMI 的執行指令</summary>

```
# 合成（Vivado 2018.2）
cd syn && vivado -mode batch -source synth_ip.tcl -tclargs 128 6.667

# bare-metal 上板（於 Final/ 執行，<build> 為輸出資料夾）
vivado -mode batch -source vivado/build_bd.tcl -tclargs <build>
xsct sw/build_sw.tcl <build>/sw <build>/stereo_zybo.hdf
python model/stereo_golden.py bin teddy <build>/board_data 128
python sw/run_board.py <build> teddy --com COM4

# Linux（板子上）
insmod stereo.ko
./stereo_app run teddy_L.bin teddy_R.bin out.bin -w 450 -h 375 -e teddy_d128_exp.bin -n 2 -s
./stereo_prof teddy_L.bin teddy_R.bin -w 450 -h 375 -A -N          # 軟體 profiling（-A cost aggregation、-N NEON）
insmod videobuf2-vmalloc.ko; insmod uvcvideo.ko
./cam_stream -d /dev/video0 -w 640 -h 360 -f 30 -n 300 -x

# 雙攝影機 + HDMI（需含 HDMI 的 bitstream；rgb2dvi 取自 Digilent vivado-library v2018.2-1）
vivado -mode batch -source vivado/build_bd_hdmi.tcl -tclargs <build> 150 <vivado-library>
python calib/stereo_calib.py <校正照片資料夾> -o <輸出資料夾>      # 相機校正，產生校正查表 rect.bin
./stereo_cam -L 0012 -m rect.bin -H -C -A -S 32 -G 10            # 板子上：HDMI、左右一致性檢查、9 × 9 cost aggregation、開機自動對齊
# 開機自動執行：將 boot/autostart.sh、stereo_lr.bin、*.ko、stereo_cam、rect.bin 放在 SD 卡 stereo/ 資料夾
```

</details>

---

## 5. 驗證（Verification）

### 5.1 規格對照

| 名詞 | 說明 |
|---|---|
| 空拍 | 匯流排上沒有資料傳輸的 clk，模擬時隨機插入，測試硬體能否正確等待 |

| 規格 | 驗證方法 | 量測值 | 結果 |
|---|---|---|---|
| F1、P1 正確性 | 模擬、bare-metal、Linux，與參考模型比對 | 三張影像，開啟與關閉 cost aggregation 皆 0 像素不同；可信度檢查、左右一致性檢查於模擬逐像素相同 | PASS |
| F1a 影像校正 | 模擬與參考模型比對；板子上與 ARM 影像校正逐對比對（`-V`） | 0 像素不同 | PASS |
| F2 AXI Master | 記憶體加入延遲與 20 % 隨機空拍 | 逐 byte 相同，未寫到範圍外 | PASS |
| F3 AXI Slave、中斷 | 暫存器 testbench、上板錯誤路徑 | 錯誤設定回報 CFG_ERR，且可恢復執行 | PASS |
| F4 驅動程式 | `stereo_app` 連跑，並與 ARM 軟體比對 | 0 像素不同 | PASS |
| F5 攝影機輸入 | 單台 640 × 360（`cam_stream`）、雙台 320 × 240（`stereo_cam`） | 單台 29.8 fps、雙台每對 frame 約 33 ms | PASS |
| F6 距離輸出 | HDMI 顯示 | 可顯示，準確度見 P6 | 功能完成 |
| F7 開機自動執行 | 板子上電，不接序列埠 | 開機自動對齊後開始 HDMI 顯示 | PASS |
| P2 處理速度 | 上板效能計數器 | no aggregation 1.006 ~ 1.008、cost aggregation 1.017 ~ 1.023 clk / 像素 | PASS |
| P3 時脈 | 佈局繞線後時序（目標 150 MHz） | 整個系統 WNS +0.131 ns；PS PLL 整數除頻，實際時脈 142.857 MHz | PASS |
| P4 即時性 | 640 × 360 硬體時間 | 1.68 ms（no aggregation） | PASS |
| P5 影像大小 | 不同寬高、非法寬高 | 40 × 24 ~ 640 × 360 正確；WIDTH = 4 回報 CFG_ERR | PASS（已測範圍） |
| P6 距離準確度 | 捲尺實測 0.5、1、2 m，每個距離取連續 100 張 frame，記錄平均誤差 ± 標準差 | — | 待測 |

### 5.2 模擬

`python sim/run_all.py` 依序執行下列腳本（共 41 次模擬），列出每項 PASS / FAIL。測試流程：參考模型產生輸入與期待值 → testbench 送入 RTL → 逐筆自動比對。

| 腳本（`sim/`） | 對象 | 測試內容 | 模擬次數 | 結果 |
|---|---|---|---|---|
| `run_units.bat` | `census5x5`、`hamming24`、`wta` | 各 2000 組參考模型向量 | 5 | PASS |
| `run_pingpong.bat` | `pingpong_buf` | 讀寫兩端隨機停頓，BANK = 1、2、16、64 | 4 | PASS |
| `run_regs.bat` | `stereo_regs` | 讀寫、W1C、中斷遮罩、錯誤設定、cost aggregation 設定 | 1 | PASS |
| `run_reader.bat` | `ddr_reader` | burst 長度 8 ~ 64、20 % 隨機空拍 | 5 | PASS |
| `run_writer.bat` | `ddr_writer` | burst 長度 8 ~ 64、20 % 隨機空拍、最後 word 不足 8 byte | 4 | PASS |
| `run_core.bat` | `stereo_core` | Tsukuba、Teddy、Cones 整張影像，隨機空拍與輸出停頓 | 5 | 逐像素相同 |
| `run_aggr.bat` | `stereo_core` + 9 × 9 cost aggregation、可信度檢查、左右一致性檢查 | 同上，Cones 另設 DLIM = 47；Teddy、Tsukuba 加唯一性、低紋理、左右一致性檢查 | 8 | 逐像素相同 |
| `run_ip.bat` | `stereo_ip` | AXI 記憶體模型，Tsukuba、Teddy、Teddy + cost aggregation（DLIM = 63）、+ 可信度檢查、+ 左右一致性檢查，每組連跑 2 次 | 6 | 逐像素相同 |
| `run_rect.bat` | `stereo_ip` 影像校正模式 | 未校正影像 + 校正查表 → 校正後影像與視差圖；一般、MIRROR、不做影像校正連跑，20 % 隨機空拍、列快取接近滿 | 3 | 逐像素相同 |

在 `ddr_writer`、`stereo_regs` 中逐一植入 12 種錯誤，testbench 全部測出，確認測試有效（突變測試，mutation testing）。

### 5.3 上板結果

| 名詞 | 說明 |
|---|---|
| 孤立雜點 | 視差與周圍 5 × 5 中值相差超過 2 的像素；用於沒有正確視差的實拍影像 |

D = 128，結果皆與參考模型 0 像素不同：

| 影像 | no aggregation | 9 × 9 cost aggregation |
|---|---|---|
| Tsukuba 384 × 288 | 111,559 clk，0.78 ms | 113,104 clk，0.79 ms |
| Teddy 450 × 375 | 169,831 clk，1.19 ms | 171,644 clk，1.20 ms |
| Cones 450 × 375 | 169,831 clk，1.19 ms | 171,641 clk，1.20 ms |

運算核心只在開頭等第一批資料約 123 clk，之後不停頓。實拍場景（雙攝影機 320 × 240，兩次拍攝相隔數秒）：

| 設定 | 孤立雜點 | 有效像素比例（左右一致性檢查） |
|---|---|---|
| no aggregation | 57.0 % | 42 % |
| 9 × 9 cost aggregation，DLIM = 48 | 7.5 % | 70 % |

顯示處理（`-E`）：前後兩次擷取顏色明顯改變的像素，由未加時間濾波的 7 ~ 8 % 降為 0.8 %；輸出與 Python 參考模型逐像素相同。

開機自動執行的設定（FPGA 影像校正 + 9 × 9 cost aggregation + 可信度檢查 + 左右一致性檢查）：每對 frame FPGA 271,000 clk（影像校正 1.34 ms、立體匹配與檢查 0.56 ms），
FPGA 與 ARM 的影像校正逐像素相同，系統每對 frame 約 33 ms，有效像素比例約 54 %。

### 5.4 功耗、效能、面積（PPA）

**效能：延遲（latency）與吞吐量**

| 項目 | 數值 |
|---|---|
| 運算管線延遲 | 17 clk（119 ns）；開啟 cost aggregation 23 clk，另需等待 4 列 + 4 像素 |
| 吞吐量 | 立體匹配每 clk 1 個像素；影像校正每 clk 1 個像素（左右依序） |
| 每對 frame 延遲 | 320 × 240（影像校正 + 9 × 9 cost aggregation + 可信度與左右一致性檢查）：1.90 ms；Teddy 450 × 375（cost aggregation）：1.20 ms |
| 系統延遲：取得一對 frame → 距離 | 約 5.8 ms（取亮度 1.8 + FPGA 1.9 + 讀回與距離 2.1）；主迴圈每對 frame 7.1 ms |

**面積：各模組**（整個系統佈局繞線後，影像校正 + 9 × 9 cost aggregation + 可信度與左右一致性檢查、D = 128）

| 模組 | LUT | FF | BRAM（36 Kb） | DSP |
|---|---|---|---|---|
| `stereo_core` | 27,001 | 26,329 | 77.5 | 1 |
| `rect_unit` | 817 | 330 | 16 | 4 |
| `stereo_regs` | 436 | 305 | 0 | 0 |
| `ddr_reader`、`ddr_writer` | 354 | 252 | 0 | 0 |
| `pingpong_buf` ×3 | 214 | 102 | 3 | 0 |
| `stereo_ip` 頂層（階段控制、unpack、pack、計數器） | 12 | 275 | 0 | 4 |
| HDMI（`vdma`、`vid_out`、`vtc`、`rgb2dvi`） | 1,545 | 2,256 | 4.5 | 0 |
| AXI Interconnect ×3 | 960 | 1,156 | 0 | 0 |

**記憶體分配**

| 種類 | 用量 | 用途 |
|---|---|---|
| FF | 31,042 個 | 管線暫存器、5 × 5 視窗、128 級特徵碼延遲線、cost aggregation 累加器、右視差暫存器 R(k) |
| BRAM | 101 個（3,636 Kb） | `stereo_core` 77.5 個（9 × 9 cost aggregation 的 8 列 Hamming distance、line buffer、右視差 RAM、FIFO）、影像校正列快取 16 個、PingPong 3 個、HDMI 4.5 個 |
| DDR | DMA 緩衝區 3 MB + 畫面緩衝區 1.44 MB | 左圖、右圖、視差圖各 1 MB（未校正影像與校正查表放在左右圖緩衝區的後段）；HDMI 800 × 600 × 24 bit |

**不同設定的比較**　前兩欄為不含 cost aggregation、單獨佈局繞線（150 MHz），後兩欄為整個系統內（142.857 MHz）。括號為 XC7Z020 使用率：

| 項目 | 運算核心 D = 64 | 運算核心 D = 128 | `stereo_ip`（影像校正 + cost aggregation + 檢查） | 整個系統（含 HDMI） |
|---|---|---|---|---|
| WNS | +0.177 ns | +0.101 ns | — | +0.131 ns |
| LUT | 4,296（8.1 %） | 8,873（16.7 %） | 28,831（54.2 %） | 31,354（58.9 %） |
| FF | 3,879（3.6 %） | 7,143（6.7 %） | 27,593（25.9 %） | 31,042（29.2 %） |
| BRAM（36 Kb） | 4 | 4 | 96.5（68.9 %） | 101（72.1 %） |
| DSP | 0 | 0 | 9 | 9（4.1 %） |
| 動態功耗（Vivado 估計） | 0.032 W | 0.048 W | 0.971 W | 2.739 W（其中 PS 1.413 W） |

D 加倍時 LUT、FF 約加倍，BRAM 與處理速度不變；cost aggregation 是 BRAM 用量最大的部分，影像校正列快取次之。

<details>
<summary>Vivado 報告原圖（整個系統，佈局繞線後）</summary>

| 資源使用率 | 時序 |
|---|---|
| ![Utilization](result/vivado/utilization.png) | ![Timing](result/vivado/timing.png) |

![Power](result/vivado/power.png)

</details>

---

## 參考資料

1. <a id="ref-1"></a>D. Scharstein and R. Szeliski, ["A taxonomy and evaluation of dense two-frame stereo correspondence algorithms,"](https://doi.org/10.1023/A:1014573219977)
   *Int. J. Comput. Vis.*, vol. 47, no. 1–3, pp. 7–42, 2002.
2. <a id="ref-2"></a>D. Scharstein and R. Szeliski, ["High-accuracy stereo depth maps using structured light,"](https://doi.org/10.1109/CVPR.2003.1211354) in *Proc. IEEE CVPR*, 2003, pp. 195–202.
3. <a id="ref-3"></a>R. Zabih and J. Woodfill, ["Non-parametric local transforms for computing visual correspondence,"](https://doi.org/10.1007/BFb0028345) in *Proc. ECCV*, 1994, pp. 151–158.
4. <a id="ref-4"></a>R. Szeliski, [*Computer Vision: Algorithms and Applications*](https://doi.org/10.1007/978-3-030-34372-9), 2nd ed. Cham, Switzerland: Springer, 2022.
5. <a id="ref-5"></a>S. Jin *et al.*, ["FPGA design and implementation of a real-time stereo vision system,"](https://doi.org/10.1109/TCSVT.2009.2026831) *IEEE Trans. Circuits Syst. Video
   Technol.*, vol. 20, no. 1, pp. 15–26, 2010.（以 FPGA 實作 Census 立體匹配的例子）
6. <a id="ref-6"></a>ARM, [*AMBA AXI and ACE Protocol Specification*](https://developer.arm.com/documentation/ihi0022/e/), ARM IHI 0022E, 2013.
7. <a id="ref-7"></a>ARM, [*AMBA 4 AXI4-Stream Protocol Specification*](https://developer.arm.com/documentation/ihi0051/a/), ARM IHI 0051A, 2010.
8. <a id="ref-8"></a>D. Gallup, J.-M. Frahm, P. Mordohai, and M. Pollefeys, ["Variable baseline/resolution stereo,"](https://doi.org/10.1109/CVPR.2008.4587671) in *Proc. IEEE CVPR*, 2008.
9. <a id="ref-9"></a>Z. Zhang, ["A flexible new technique for camera calibration,"](https://doi.org/10.1109/34.888718) *IEEE Trans. Pattern Anal. Mach. Intell.*, vol. 22, no. 11,
   pp. 1330–1334, 2000.
