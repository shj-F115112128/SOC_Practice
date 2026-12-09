# 期末專案：雙眼立體視覺深度估測加速器

平台：Zybo Z7-20（Zynq-7000, XC7Z020），開發環境 Vivado 2018.2，Linux 4.9（沿用 HW3、HW4 的環境）。

> 進行中。目前完成運算核心（RTL）與模擬驗證；AXI wrapper、Linux 驅動程式、上板量測尚未完成，見[進度](#進度)。

## 題目

左、右兩台相機拍同一個場景，同一個物體在兩張影像中的水平位置會有差距，稱為視差（disparity）。視差越大，物體越近：

```
距離 Z = f × B / d        f：焦距（像素）　B：兩相機間距　d：視差（像素）
```

本專案以 FPGA 硬體計算整張影像每個像素的視差，得到深度圖。系統需包含：

1. AXI wrapper：Master（自行讀寫 DDR 中的影像）與 Slave（CPU 設定參數、讀取狀態）
2. RTL 模組：立體匹配運算
3. Linux 驅動程式與應用程式
4. Bonus：PPA（功耗、效能、面積）分析，含記憶體存取次數

## 演算法

採用 Census 轉換加 Hamming 距離，只需比較器與加法器，不需乘法器。演算法逐位元定義在
[`model/stereo_golden.py`](model/stereo_golden.py)，硬體輸出必須與它完全相同。

| 步驟 | 做法 |
|---|---|
| 1. Census 轉換 | 每個像素取 5×5 視窗，24 個鄰居依序與中心比較，比中心暗記 1，得到 24 bit 特徵碼 |
| 2. 匹配代價（matching cost） | 左圖 (x, y) 與右圖 (x − d, y) 的特徵碼做 XOR 後計算 1 的個數（Hamming 距離），d = 0 … D−1 |
| 3. 代價聚合（cost aggregation，選配） | 每個 d 的代價在 5×5 範圍內加總，降低雜訊 |
| 4. 取最小值（winner-take-all） | D 個代價中最小者的 d 即為視差；同分取較小的 d |

輸入影像已經過校正（rectified），對應點只會在同一列，因此只需沿水平方向搜尋。四周 2 個像素無法取完整視窗，輸出 0。

## 測試資料與品質

使用 Middlebury Stereo 資料集 [1][2]，附有正確視差（ground truth）。品質以「誤差大於 1 像素的比例」（bad pixel %）表示，
排除四周 10 個像素：

| 影像 | 大小 | 視差範圍 D | 不做代價聚合 | 5×5 代價聚合 |
|---|---|---|---|---|
| Tsukuba | 384 × 288 | 16 | 41.4 % | 17.3 % |
| Teddy | 450 × 375 | 64 | 53.5 % | 19.4 % |
| Cones | 450 × 375 | 64 | 44.7 % | 15.1 % |

數值由 `python stereo_golden.py run <影像> [--aggr]` 計算。代價聚合可將錯誤率降到約三分之一，代價是增加 BRAM 與加法器，
列入 PPA 比較項目。

## 系統架構

```
Pcam（MIPI，即時拍攝）或 SD 卡資料集（左圖、右圖）→ Linux 應用程式 → DDR
                                       │ AXI4（HP 埠）
  ┌────────────────────────────────────┴──────────────────────────────────────┐
  │ PL：stereo_ip                                                              │
  │  AXI4 讀取 → PingPong（左）、PingPong（右）→ stereo_core → PingPong（輸出）→ AXI4 寫入 │
  │  AXI4-Lite Slave：控制暫存器、PPA 計數器、中斷                                   │
  └───────────────────────────────────────────────────────────────────────────┘
                                       │ 中斷
DDR（視差圖）← Linux 驅動程式 ← 應用程式存成深度圖
```

**記憶體配置**：左圖、右圖與視差圖都放在 DDR，經同一個 HP 埠存取。左右圖各用一個 PingPong 緩衝器（每個 bank 32 word
= 256 像素），由讀取排程器輪流發出 AXI4 burst 補充資料；視差結果經輸出 PingPong 緩衝器寫回 DDR。一個 bank 可供運算核心
使用 256 clk，足以涵蓋另一路 burst 與 DDR 更新的等待，運算核心不會因等待資料而停頓。

### 運算核心 `stereo_core`

輸入、輸出皆為 AXI4-Stream：輸入 `tdata` 低 8 bit 為左像素、高 8 bit 為右像素，輸出 `tdata` 為視差；`tuser` 標示一張影像的第一個像素，`tlast` 標示每列最後一個像素。輸入的 `tuser`、`tlast` 位置與設定的寬高不符時，`sync_err` 拉高。每 clk 處理一對左右像素：

| 級 | 模組 | 延遲 | 說明 |
|---|---|---|---|
| A | 輸入計數 | — | 依 raster 順序計算 x、y |
| B | [`line_buffer5`](rtl/line_buffer5.vhd) ×2 | 1 clk | 左右各 4 條 BRAM，輸出同一行上下 5 個像素 |
| C | 5×5 視窗 | 1 clk | 移位暫存器 |
| D | [`census5x5`](rtl/census5x5.vhd) ×2 | 1 clk | 左右各一 |
| E | 右圖特徵碼延遲線 | 1 clk | 第 d 格為 x − d 的特徵碼 |
| F–G | [`hamming24`](rtl/hamming24.vhd) ×D | 2 clk | D 個代價同時計算 |
| H | [`wta`](rtl/wta.vhd) | log₂D clk | 二元比較樹 |
| — | FIFO + 輸出排序器 | — | 邊界像素直接輸出 0，內部像素依序從 FIFO 取出，共輸出 W × H 個視差 |

`in_ready` 依 FIFO 剩餘空間決定，管線內的結果一定放得進 FIFO，因此運算管線本身不需停頓。

## 驗證結果

**單元模擬**（Vivado 2018.2 xsim，測試向量由 golden model 產生）：

| 模組 | 測試內容 | 結果 |
|---|---|---|
| `census5x5` | 2000 組（含全平、全亮、全暗等特例） | PASS |
| `hamming24` | 2000 組 | PASS |
| `wta` D = 16、64、128 | 各 2000 組（含大量同分） | PASS |
| `pingpong_buf` bank 1、2、16、64 word | 2 張影像 × 1000 word，讀寫兩端隨機停頓 | PASS |

**整張影像模擬**（`stereo_core`，與 golden model 逐像素比對）：

| 影像 | D | 輸入條件 | 像素數 | 結果 | clk 數 |
|---|---|---|---|---|---|
| Tsukuba | 16 | 輸入 20 % 空拍、輸出 30 % 不收 | 110,592 | 全部相同 | 159,039 |
| Teddy | 64 | 連續輸入 | 168,750 | 全部相同 | 169,667 |
| Teddy | 128 | 輸入 20 % 空拍、輸出 30 % 不收 | 168,750 | 全部相同 | 241,925 |
| Cones | 128 | 連續輸入 | 168,750 | 全部相同 | 169,668 |

連續輸入時約 1.005 clk 處理一個像素，多出的部分是管線填滿與最後兩列邊界；D = 128 只多 1 clk（WTA 多一層）。
D = 128 的期待值中約 9 % 像素的視差 ≥ 64，視差的最高位元確實有被測到。

**合成與佈局繞線**（`stereo_core`，XC7Z020，150 MHz，out-of-context）。本專案採用 D = 128，D = 64 列出供 PPA 比較：

| 項目 | D = 64 | D = 128 |
|---|---|---|
| 時序 | WNS +0.177 ns | WNS +0.101 ns（皆達成 150 MHz） |
| LUT | 4,296（8.1 %） | 8,873（16.7 %） |
| FF | 3,879（3.6 %） | 7,143（6.7 %） |
| BRAM | 8 個 RAMB18（line buffer） | 8 個 RAMB18（不隨 D 增加） |
| DSP | 0 | 0 |
| 功耗（Vivado 估計） | 0.136 W（動態 0.032 W） | 0.152 W（動態 0.048 W） |

LUT、FF 約隨 D 線性增加（D 個 Hamming 與右圖特徵碼延遲線），BRAM 只與影像寬度有關。D = 128 的關鍵路徑是延遲線的
致能訊號（扇出 3,242，繞線 5.8 ns），整合進完整系統時需注意。150 MHz 下一張 Teddy 約 1.13 ms（169,667 clk × 6.67 ns），
處理速度與 D 無關。

## 執行方式

需要 Vivado 2018.2、Python 3（`numpy`、`Pillow`）。

```
cd model
python stereo_golden.py run teddy --aggr      # golden model：計算視差、輸出 bad pixel %
python stereo_golden.py vectors ../sim/vectors

cd ../sim
run_units.bat        # census / hamming / wta 單元模擬
run_pingpong.bat     # PingPong 緩衝器單元模擬
run_core.bat         # stereo_core 整張影像模擬（先產生串流向量）
run_reader.bat       # DDR 讀取端 + PingPong + AXI 記憶體模型（PingPong bank 8 / 16 / 32 / 64 word）

cd ../syn
vivado -mode batch -source synth_core.tcl -tclargs 128 6.667  # D = 128、150 MHz 合成（D = 64 比較用：-tclargs 64 6.667）
```

## 進度

| 項目 | 狀態 |
|---|---|
| golden model、測試資料 | 完成 |
| 運算核心 RTL（Census、Hamming、WTA、line buffer、`stereo_core`）與模擬 | 完成 |
| PingPong 緩衝器 | 完成 |
| AXI4 讀取（含左右讀取排程）與 AXI 記憶體模型 | 完成（模擬） |
| AXI4 寫入、AXI4-Lite Slave、PPA 計數器 | 進行中 |
| UVC 攝影機驅動程式模組（`uvcvideo.ko`、`videobuf2-vmalloc.ko`，USB 攝影機備用） | 已編譯，未上板 |
| 代價聚合 RTL | 未開始 |
| Block Design、Linux 驅動程式與應用程式、上板驗證 | 未開始 |
| Pcam 按鈕快門擷取（平移拍攝左右圖）、測距 | 未開始 |
| 結果輸出：UART（距離）、SD（深度圖）、HDMI、Ethernet（設定 IP / mask / gateway，以 TCP 傳送到電腦） | 未開始 |
| 技術文件（Specifications、Breakdown、Design、Verification）、PPA 分析 | 未開始 |

## 檔案

```
Final/
├─ data/    Middlebury 灰階影像（*_L、*_R）、正確視差（*_gt）、golden model 輸出（*_disp*）
├─ model/   stereo_golden.py
├─ rtl/     census5x5、hamming24、wta、line_buffer5、stereo_core、pingpong_buf、ddr_reader
├─ sim/     testbench、AXI 記憶體模型（axi_mem_bfm）、單元測試向量、run_*.bat
├─ linux/   UVC 驅動程式模組與編譯腳本 build_uvc.sh
└─ syn/     synth_core.tcl
```

## 參考資料

1. D. Scharstein and R. Szeliski, "A taxonomy and evaluation of dense two-frame stereo correspondence algorithms,"
   *International Journal of Computer Vision*, vol. 47, no. 1–3, pp. 7–42, 2002.（Tsukuba）
2. D. Scharstein and R. Szeliski, "High-accuracy stereo depth maps using structured light," in *Proc. IEEE CVPR*,
   2003, pp. 195–202.（Teddy、Cones）
3. R. Zabih and J. Woodfill, "Non-parametric local transforms for computing visual correspondence," in *Proc. ECCV*,
   1994, pp. 151–158.（Census 轉換）
