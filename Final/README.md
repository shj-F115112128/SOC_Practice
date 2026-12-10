# 期末專案：雙眼立體視覺深度估測加速器

平台：Zybo Z7-20（Zynq-7000, XC7Z020），開發環境 Vivado 2018.2，Linux 4.9（沿用 HW3、HW4 的環境）。

> 進行中。整個 IP（`stereo_ip`：運算核心、AXI4 讀取 / 寫入 Master、AXI4-Lite 暫存器）已完成 RTL、模擬驗證、合成，
> 並在 Zybo Z7-20 上以 bare-metal 程式與 Linux 驅動程式驗證；雙 USB 攝影機即時串流進行中，見[進度](#進度)。

## 題目

### 深度估測

左、右兩台相機拍同一個場景，同一個點在兩張影像中的水平位置會有差距，稱為視差（disparity）d。物體越近，視差越大，
距離可由視差直接換算：

```
距離 Z = f × B / d        f：焦距（像素）　B：兩相機間距（基線，baseline）　d：視差（像素）
```

換算本身每個像素只需一次除法；困難在於求出 d：必須替左圖每個像素，在右圖找出「同一個點」在哪裡。
這個步驟稱為立體匹配（stereo matching），也是本專案要加速的對象。

### 加速對象：立體匹配

左右影像已校正（rectified），同一個點只會出現在同一列，因此左圖 (x, y) 只需和右圖同一列的 D 個候選位置
(x − 0, y) … (x − (D − 1), y) 比較，取最相似者的位移量作為 d。本專案 D = 128。

運算量隨「像素數 × D」成長：

| 影像 | 像素數 | 每張的比對次數（× D = 128） | 30 fps 時每秒的比對次數 |
|---|---|---|---|
| Middlebury Teddy 450 × 375 | 168,750 | 2,160 萬 | — |
| 攝影機 640 × 360 | 230,400 | 2,949 萬 | 8.8 億 |

每次比對是兩個 24 bit 特徵碼的 XOR 與 1 的個數計算（見[演算法](#演算法)）。以 Zybo Z7-20 實測：

| 實作 | Teddy 450 × 375，D = 128 | 攝影機 640 × 360，D = 128 |
|---|---|---|
| ARM Cortex-A9 軟體（單執行緒，`stereo_app -s`） | 862.9 ms | 約 1.18 s（依像素數換算） |
| FPGA 硬體 `stereo_ip`（含驅動程式呼叫） | 1.24 ms | 1.68 ms |
| 加速倍數 | 約 700 倍 | 約 700 倍 |

軟體每秒不到 1 張，無法處理即時影像；硬體每張不到 2 ms，30 fps 攝影機每張的 33 ms 中只佔約 5 %。

### 軟硬體分工

| 步驟 | 執行者 |
|---|---|
| 影像擷取、轉灰階、寫入 DDR | ARM（Linux 應用程式） |
| 立體匹配（Census 轉換、匹配代價、取最小值），輸出視差圖 | **FPGA（`stereo_ip`）** |
| 視差換算距離、顯示或輸出結果 | ARM（Linux 應用程式） |

系統需包含：

1. AXI wrapper：Master（自行讀寫 DDR 中的影像）與 Slave（CPU 設定參數、讀取狀態）
2. RTL 模組：立體匹配運算
3. Linux 驅動程式與應用程式
4. Bonus：PPA（功耗、效能、面積）分析，含記憶體存取次數

## 演算法

立體匹配要回答：「左圖這個像素，對應到右圖同一列的哪個位置？」做法是替每個像素算出描述其周圍紋理的特徵碼，
再比較左右特徵碼的差異，差異最小的位置即為對應點。採用 Census 轉換與 Hamming 距離 [3]，只需比較器與加法器，
不需乘法器，適合硬體實作。

演算法逐位元定義在 [`model/stereo_golden.py`](model/stereo_golden.py)（golden model），硬體輸出必須與它逐像素相同。

### 方法選擇：稠密與稀疏立體視覺

立體匹配有兩類做法：

| | 稀疏（sparse，特徵點式） | 稠密（dense，本專案） |
|---|---|---|
| 做法 | 先偵測特徵點（keypoint，如 SIFT、ORB 的角點），只對特徵點計算描述子並配對 | 每個像素都計算特徵碼，在右圖同一列搜尋 D 個位置 |
| 輸出 | 數百至數千個點有深度 | 每個像素都有深度，即完整深度圖 |
| 典型用途 | 相機姿態估測、SLAM、影像拼接 | 深度圖、測距、避障、3D 重建 |
| 運算量 | 小，CPU 即可處理 | 大（640 × 360、D = 128、30 fps 時每秒 8.8 億次比對） |
| 硬體實作 | 特徵點數量與位置不固定，記憶體存取不規則 | 影像依序串流、存取規則，可做成每時脈一個像素的管線 |

本專案的 Census 特徵碼與 ORB 使用的 BRIEF 描述子屬同一類二元描述子：比較周圍像素亮暗得到一串 bit，以 Hamming 距離
比對。差別在於稀疏做法只在特徵點上計算，本專案則**把每個像素都當成特徵點**，因此能得到完整深度圖；也因為每個像素
都要計算，運算量超出 CPU 能力，需要 FPGA 加速。

### 步驟 1：Census 轉換（特徵碼）

每個像素取 5 × 5 視窗，24 個鄰居依序與中心比較，**比中心暗記 1，否則記 0**，得到 24 bit 特徵碼。
例（中心值 100）：

```
 灰階值                     比較結果（● 為中心）
 90 120 100  80 130         1 0 0 1 0
110  95 105 140  70         0 1 0 0 1
 60 100 [100] 99 101   →    1 0  ●  1 0
130  85 100 100 115         0 1 0 0 0
 50 200 100  97 100         1 0 0 1 0
```

由左上往右下排列（略過中心），第一個鄰居為 bit 23：特徵碼 = 1001 0010 0110 1001 0001 0010（0x926912）。

特徵碼只記錄「鄰居比中心亮或暗」，與絕對亮度無關，因此左右影像曝光不同時仍能正確比對。

### 步驟 2：匹配代價（matching cost）

左圖 (x, y) 與右圖 (x − d, y) 的特徵碼做 XOR，計算結果中 1 的個數（Hamming 距離），即兩者有幾個 bit 不同：

```
C(d) = popcount( CL(x, y) XOR CR(x − d, y) )      d = 0, 1, …, D − 1
```

例：CL = 0x926912、CR = 0x926B12，XOR = 0x000200，只有 1 個 bit 不同，C(d) = 1（非常相似）。

C(d) 範圍 0 ~ 24，越小越相似。每個像素得到 D 個代價。x − d 落在影像左邊界外時，C(d) 設為 31，大於任何有效值，不會被選中。

### 步驟 3：取最小值（winner-take-all, WTA）

D 個代價中最小者的 d 即為視差；同分時取較小的 d。例（D = 8）：

```
d    :  0  1  2  3  4  5  6  7
C(d) : 12 10  7  1  6  1  9 11      d = 3 與 d = 5 同分 → 視差 = 3
```

### 邊界與選配步驟

- 四周 2 個像素無法取完整 5 × 5 視窗，視差輸出 0
- 代價聚合（cost aggregation，選配）：每個 d 的代價在 5 × 5 範圍內加總後再取最小值，可降低雜訊（見下表），
  目前硬體未實作，列入 PPA 比較項目

### 硬體對應

步驟 1 ~ 3 全部由 `stereo_core` 管線完成：左右各一組 Census 單元，D 個 Hamming 單元同時計算 D 個代價，
再由 log₂D 層比較樹取最小值，每個時脈處理一個像素（見[運算核心](#運算核心-stereo_core)）。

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

錯誤的像素主要集中在遮蔽區（occlusion，只有一台相機看得到的區域）與無紋理區（如白牆），這些位置沒有可靠的對應點。

## 距離精度分析

### 誤差來源

Z = f × B / d 是針孔相機模型在影像已校正時的幾何關係，本身沒有近似；距離誤差來自 f、B、d 三個輸入的誤差：

```
ΔZ / Z ≈ Δf / f + ΔB / B + Δd / d
```

| 來源 | 降低誤差的方法 | 驗證方式 |
|---|---|---|
| 焦距 f | 以棋盤格校正（OpenCV `stereoCalibrate`）求得，不使用規格估算值 | 校正的重投影誤差（reprojection error） |
| 基線 B | 由校正求得，並以尺實測交叉比對 | 校正值與實測值的差異 |
| 視差 d | 匹配正確率；d 為整數，另有最多 ±0.5 像素的量化誤差 | Middlebury ground truth 的 bad pixel %（見上節） |

### 視差量化造成的理論精度

視差差 1 像素所對應的距離差（深度解析度）為 ΔZ ≈ Z² / (f × B)。以 640 × 360 攝影機為例
（f ≈ 705 像素、B ≈ 7 cm，為規格估算值，校正後更新）：

| 距離 Z | 視差 d | ±0.5 像素造成的誤差 | 相對誤差 |
|---|---|---|---|
| 0.5 m | 98.7 | ±0.25 cm | ±0.5 % |
| 1 m | 49.4 | ±1 cm | ±1 % |
| 2 m | 24.7 | ±4 cm | ±2 % |
| 3 m | 16.4 | ±9 cm | ±3 % |

相對誤差與距離成正比，越近越準，為立體視覺的物理特性。可量測的最近距離由 D 決定（d ≤ 127，Z ≥ f × B / 127 ≈ 0.39 m），
因此有效工作範圍訂為 0.4 ~ 2 m，誤差目標為 2 % 以內。

### 實測方法

1. 校正：以棋盤格拍攝 15 ~ 20 組左右影像，求得 f、B 與重投影誤差
2. 距離量測：將有紋理的平板放在以捲尺量測的 0.5、0.75、1、1.5、2 m 處，取影像中央區域視差的中位數換算 Z
   （中位數可排除少數匹配錯誤的像素）
3. 依下表比較量測值與實際距離，誤差需在理論精度與誤差目標內：

| 實際距離 | 量測視差 d | 換算距離 Z | 誤差 | 理論精度 | 結果 |
|---|---|---|---|---|---|
| 0.5 m | | | | ±0.5 % | 待測 |
| 1 m | | | | ±1 % | 待測 |
| 2 m | | | | ±2 % | 待測 |

### 精度提升（選配）

次像素內插（sub-pixel interpolation）：以最小代價及其左右相鄰兩個代價擬合拋物線，求出小數視差，可將量化誤差由
±0.5 像素降至約 ±0.1 像素。內插可在 ARM 上計算，硬體只需多輸出相鄰兩個代價。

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

### DDR 讀取端與寫入端

| 模組 | 說明 |
|---|---|
| [`ddr_reader`](rtl/ddr_reader.vhd) | AXI4 讀取 Master。左右兩通道輪流（round-robin），通道的 PingPong 有空 bank 才發一個 burst（BANK 個 word） |
| [`ddr_writer`](rtl/ddr_writer.vhd) | AXI4 寫入 Master。輸出 PingPong 封存一個 bank 才發一個 burst，AW → W → 等 B 回應後再發下一個；最後一個 word 依視差圖 byte 數設定 WSTRB，只寫有效 byte；BRESP 錯誤時 `wr_err` 拉高 |

兩者的 burst 都不跨 4 KB 邊界（起始位址 256 B 對齊，BANK × 8 整除 4096），1 word = 64 bit = 8 個像素或視差。

### 頂層 [`stereo_ip`](rtl/stereo_ip.vhd)

把讀取端、三顆 PingPong、運算核心、寫入端與暫存器接在一起，另含：

| 部分 | 說明 |
|---|---|
| unpack | 左右 PingPong 各取 1 個 word，拆成 8 對像素送進運算核心（AXI4-Stream，附 `tuser`、`tlast`）；用完 8 個像素（或最後一個像素）才取下一個 word |
| pack | 運算核心的 8 個視差組成 1 個 word 寫進輸出 PingPong；最後一個 word 不足 8 個時補 0，寫回 DDR 時由 WSTRB 只寫有效 byte |
| 控制 | START 同一個 clk 清除三顆 PingPong、啟動讀取端、寫入端與運算核心；最後一個寫入 burst 收到 B 回應時結束並發出中斷 |
| PPA 計數器 | CYCLES、IN_WAIT、OUT_BLOCKED（見下表）；START 時清除 |

像素數與列內位置都用倒數計數器，判斷「最後一個」只需和 0 比較，使頂層維持 150 MHz。

### AXI4-Lite 暫存器 [`stereo_regs`](rtl/stereo_regs.vhd)

CPU 經 AXI4-Lite 設定參數、啟動運算、讀取狀態與 PPA 計數器。暫存器皆 32 bit，位址為 byte offset：

| 位址 | 名稱 | 存取 | 說明 |
|---|---|---|---|
| 0x00 | CTRL | W | bit 0 START：寫 1 啟動一張影像（忙碌中忽略） |
| 0x04 | STATUS | R | bit 0 BUSY、bit 1 DONE、bit 2 SYNC_ERR、bit 3 AXI_ERR、bit 4 CFG_ERR |
| 0x08 | INT_STATUS | R / W1C | bit 0 DONE、bit 1 ERR；寫 1 清除 |
| 0x0C | INT_ENABLE | R / W | bit 0 DONE、bit 1 ERR |
| 0x10 | SRC_L | R / W | 左圖起始位址（256 B 對齊，bit 7:0 固定為 0） |
| 0x14 | SRC_R | R / W | 右圖起始位址 |
| 0x18 | DST | R / W | 視差圖起始位址 |
| 0x1C | WIDTH | R / W | 影像寬度（bit 10:0） |
| 0x20 | HEIGHT | R / W | 影像高度（bit 10:0） |
| 0x24 | PARAM | R | bit 15:0 = D（128）、bit 31:16 = 最大寬度（1280） |
| 0x28 | CYCLES | R | PPA：啟動到最後一個寫入 burst 回應的 clk 數 |
| 0x2C | RD_BURSTS | R | PPA：AXI4 讀取 burst 數 |
| 0x30 | WR_BURSTS | R | PPA：AXI4 寫入 burst 數 |
| 0x34 | IN_WAIT | R | PPA：輸入階段運算核心沒有收到像素的 clk 數 |
| 0x38 | OUT_BLOCKED | R | PPA：運算核心有輸出但下游不收的 clk 數 |

寬高需滿足 5 ≤ WIDTH ≤ 1280、HEIGHT ≥ 5 才會啟動，否則設定 CFG_ERR 並觸發 ERR 中斷。SYNC_ERR 或 AXI_ERR 由 0 變 1
時也觸發 ERR 中斷。中斷輸出 `irq` = (INT_STATUS AND INT_ENABLE) ≠ 0，高準位觸發（level-high）。

## 驗證結果

**單元模擬**（Vivado 2018.2 xsim，測試向量由 golden model 產生）：

| 模組 | 測試內容 | 結果 |
|---|---|---|
| `census5x5` | 2000 組（含全平、全亮、全暗等特例） | PASS |
| `hamming24` | 2000 組 | PASS |
| `wta` D = 16、64、128 | 各 2000 組（含大量同分） | PASS |
| `pingpong_buf` bank 1、2、16、64 word | 2 張影像 × 1000 word，讀寫兩端隨機停頓 | PASS |
| `ddr_writer` + 輸出 PingPong | 連續兩張（8,005 B、37 B）與 168,750 B；BANK 8、32、64；wready 20 % 隨機空拍；監看 AW / W 並經 AXI 讀回整塊比對（含 WSTRB 未寫的 byte 保留原值） | PASS |
| `stereo_regs` | 各暫存器讀寫、WSTRB、W1C、AW / W 先後到達、B / R 延遲收下、START 條件、CFG_ERR、中斷與遮罩、PPA 計數器讀回 | PASS |

**整個 IP 模擬**（`stereo_ip`，D = 128）：CPU 端照驅動程式的流程經 AXI4-Lite 寫位址、寬高、START，等中斷後讀狀態與
PPA 計數器；影像從 AXI 記憶體模型（讀取延遲 24 clk、DDR 更新 45 / 1161 clk）讀入，寫回的每個 byte 都和 golden model
比對，並檢查不寫到視差圖範圍外、每個像素剛好寫一次。每組連跑 2 次（重新啟動、計數器清除）：

| 影像 | 記憶體條件 | 結果 | CYCLES | clk / 像素 | IN_WAIT | OUT_BLOCKED | 讀 / 寫 burst |
|---|---|---|---|---|---|---|---|
| Tsukuba 左上 40 × 24 | 無空拍 | 全部相同 | 1,212 | 1.262 | 119 | 0 | 8 / 4 |
| Tsukuba 384 × 288 | 讀取、寫入各 20 % 隨機空拍 | 全部相同 | 111,558 | 1.008 | 132 | 0 | 864 / 432 |
| Teddy 450 × 375 | 無空拍 | 全部相同 | 169,804 | 1.006 | 119 | 0 | 1,320 / 660 |

IN_WAIT 幾乎都是開頭等第一批資料（讀取延遲加左右各一個 burst）；之後 PingPong 足以吸收 DDR 延遲與空拍，運算核心
不因等資料而停頓，整個 IP 的速度與運算核心單獨模擬相同（約 1.006 clk / 像素）。150 MHz 下一張 Teddy 約 1.13 ms。

`ddr_writer` 與 `stereo_regs` 的 testbench 以突變測試（mutation testing）確認有效：在 RTL 中逐一植入 12 種錯誤
（例如 W1C 失效、WSTRB 錯誤、WLAST 提早一拍、忙碌中仍可啟動、中斷不受 INT_ENABLE 遮罩），全部被測出。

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

`ddr_writer`、`stereo_regs` 各自合成（VHDL-93，150 MHz）：WNS +1.842 ns / 139 LUT / 109 FF、WNS +3.052 ns / 165 LUT / 179 FF。

整個 `stereo_ip`（D = 128，150 MHz，`syn/synth_ip.tcl`）：WNS +0.100 ns、WHS +0.096 ns，9,496 LUT（17.9 %）、7,902 FF（7.4 %）、
BRAM 7 個 tile（運算核心 line buffer 8 個 RAMB18、三顆 PingPong 各 1 個 RAMB36）、3 個 DSP（W × H），功耗 0.181 W（動態 0.077 W）。關鍵路徑仍是運算核心延遲線的致能訊號
（扇出 3,226）。

**上板驗證**（Zybo Z7-20，`vivado/build_bd.tcl` + `sw/`）：Block Design 為 Zynq PS + `stereo_ip`，M_AXI_GP0 接暫存器
（0x43C00000）、`m_axi` 經 AXI Interconnect（AXI4 → AXI3）接 S_AXI_HP0（64 bit）、`irq` 接 IRQ_F2P[0]（GIC ID 61）。
PL 時脈 FCLK_CLK0 設 150 MHz，PS 的 IO PLL（1 GHz）整數除頻後實際為 142.857 MHz；完整實作 WNS +0.297 ns、WHS +0.016 ns，
全系統 10,136 LUT（19.1 %）、8,756 FF（8.2 %）、7 個 BRAM tile、3 個 DSP，PL 動態功耗約 0.10 W（PS7 另計 1.41 W）。

bare-metal 測試程式 [`sw/stereo_test.c`](sw/stereo_test.c) 照驅動程式的流程操作：視差區先填 0xA5、flush D-cache，寫
位址、寬高、INT_ENABLE、START，等中斷（ISR 讀 INT_STATUS 後寫 1 清除），讀 STATUS 與 PPA 計數器，invalidate D-cache 後
和 golden 逐像素比對，並檢查影像之後的 byte 沒被寫到。每張影像連跑 2 次，接著測錯誤路徑（WIDTH = 4 → CFG_ERR、ERR 中斷、
DDR 不被寫入），再跑一次確認能恢復。PC 端另外經 JTAG 讀回視差圖，再和 golden model 比對一次：

| 影像 | 結果 | CYCLES | clk / 像素 | 實際時間 | IN_WAIT | OUT_BLOCKED | 讀 / 寫 burst |
|---|---|---|---|---|---|---|---|
| Tsukuba 384 × 288 | 全部相同 | 111,559 | 1.008 | 0.78 ms | 123 | 0 | 864 / 432 |
| Teddy 450 × 375 | 全部相同 | 169,831 | 1.006 | 1.19 ms | 123 | 0 | 1,320 / 660 |
| Cones 450 × 375 | 全部相同 | 169,831 | 1.006 | 1.19 ms | 123 | 0 | 1,320 / 660 |

錯誤路徑三張都正確（INT_STATUS = ERR、STATUS = CFG_ERR、DDR 沒被改寫），恢復後再跑也全部相同。板上 CYCLES 只比模擬多
約 27 clk（實際 DDR 與 AXI Interconnect 的延遲），IN_WAIT 仍只有開頭等第一批資料，真實 DDR 沒有拖慢運算核心。
實際時間 = CYCLES ÷ 142.857 MHz（ARM 計時器量到 1,190 μs，與 169,831 clk 相符）。

**Linux 驅動程式驗證**（Zybo Z7-20，Linux 4.9，[`driver/`](driver/)）：`stereo.ko` 為 platform driver，由 device tree
節點（[`driver/stereo-node.dtsi`](driver/stereo-node.dtsi)）取得暫存器位址與中斷，配置三塊 1 MB 實體連續 DMA 緩衝區
（左圖、右圖、視差圖）供 `mmap`；`ioctl(STEREO_IOC_RUN)` 設定寬高、啟動，等中斷後回傳狀態與 PPA 計數器。
應用程式 [`driver/stereo_app.c`](driver/stereo_app.c) 讀入左右圖、呼叫驅動程式，並與 golden 視差及 ARM 軟體計算結果比對：

| 影像 | 結果（每張連跑 2 次） | CYCLES | 驅動程式呼叫時間（ioctl） | ARM 軟體 |
|---|---|---|---|---|
| Tsukuba 384 × 288 | 0 / 110,592 像素不同 | 111,559 | 835 μs | — |
| Teddy 450 × 375 | 0 / 168,750 像素不同 | 169,830 | 1,237 μs | 862.9 ms（與硬體 0 像素不同） |
| Cones 450 × 375 | 0 / 168,750 像素不同 | 169,833 | 1,231 μs | — |

**攝影機串流**（Logitech C270，640 × 360 YUYV，30 fps）：[`driver/cam_stream.c`](driver/cam_stream.c) 以 V4L2 擷取
（[`driver/v4l2_cam.c`](driver/v4l2_cam.c)，關閉自動曝光優先以維持 fps），取 Y 成灰階後同時當左右圖送進 `stereo_ip`；
左右圖相同時視差應全為 0，用來檢查擷取到硬體的整條路徑。連續 300 張：約 29.8 fps、0 張掉格、灰階轉換 1.92 ms、
硬體 1.68 ms（231,896 clk，1.007 clk / 像素），300 張視差全為 0。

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
run_writer.bat       # DDR 寫入端 + 輸出 PingPong + AXI 記憶體模型
run_regs.bat         # AXI4-Lite 暫存器與中斷
run_ip.bat           # 整個 stereo_ip：AXI4-Lite 控制 + AXI 記憶體模型，逐像素比對（加 small 只跑 40x24）

cd ../syn
vivado -mode batch -source synth_core.tcl -tclargs 128 6.667  # 運算核心，D = 128、150 MHz（D = 64 比較用：-tclargs 64 6.667）
vivado -mode batch -source synth_ip.tcl -tclargs 128 6.667    # 整個 stereo_ip
```

上板（另需 SDK 2018.2、Python `pyserial`；`<build>` 為建置輸出資料夾，Zybo 的 UART 為 COM4）：

```
vivado -mode batch -source vivado/build_bd.tcl -tclargs <build>      # Block Design、bitstream、hdf
xsct sw/build_sw.tcl <build>/sw <build>/stereo_zybo.hdf              # bare-metal 測試程式
python model/stereo_golden.py bin teddy <build>/board_data 128       # 左右圖與 golden 視差（原始 byte）
python sw/run_board.py <build> teddy --com COM4                      # JTAG 下載並執行，收 UART，讀回比對
```

`run_board.py` 以 JTAG cable 序號選板（`--cable`），同時接多塊板子時不會下載到別塊。

## 進度

| 項目 | 狀態 |
|---|---|
| golden model、測試資料 | 完成 |
| 運算核心 RTL（Census、Hamming、WTA、line buffer、`stereo_core`）與模擬 | 完成 |
| PingPong 緩衝器 | 完成 |
| AXI4 讀取（含左右讀取排程）與 AXI 記憶體模型 | 完成（模擬） |
| AXI4 寫入（`ddr_writer`）、AXI4-Lite Slave 與中斷（`stereo_regs`） | 完成（模擬） |
| 頂層 `stereo_ip` 整合（unpack / pack、PPA 計數器）與整張影像 AXI 模擬、合成 | 完成（模擬） |
| UVC 攝影機驅動程式模組（`uvcvideo.ko`、`videobuf2-vmalloc.ko`） | 完成（C270 上板，640 × 360 YUYV 約 30 fps） |
| 代價聚合 RTL | 未開始 |
| Block Design（PS + `stereo_ip`）與 bare-metal 上板驗證 | 完成（Tsukuba、Teddy、Cones 逐像素相同） |
| Linux 驅動程式（`stereo.ko`）與應用程式（`stereo_app`） | 完成（Tsukuba、Teddy、Cones 逐像素相同） |
| 單顆攝影機串流（`cam_stream`：V4L2 擷取 → 灰階 → `stereo_ip`） | 完成（約 30 fps，硬體每張 1.68 ms） |
| 雙 USB 攝影機同時串流、棋盤格校正、測距與精度實測 | 進行中 |
| 結果輸出：UART（距離）、SD（深度圖）、HDMI、Ethernet（設定 IP / mask / gateway，以 TCP 傳送到電腦） | 未開始 |
| 技術文件（Specifications、Breakdown、Design、Verification）、PPA 分析 | 未開始 |

## 檔案

```
Final/
├─ data/    Middlebury 灰階影像（*_L、*_R）、正確視差（*_gt）、golden model 輸出（*_disp*）
├─ model/   stereo_golden.py
├─ rtl/     census5x5、hamming24、wta、line_buffer5、stereo_core、pingpong_buf、ddr_reader、ddr_writer、stereo_regs、stereo_ip（頂層）
├─ sim/     testbench、AXI 記憶體模型（axi_mem_bfm）、單元測試向量、run_*.bat
├─ linux/   UVC 驅動程式模組與編譯腳本 build_uvc.sh
├─ driver/  stereo.c / stereo.h（Linux 驅動程式）、stereo_app.c、v4l2_cam.c / .h、cam_stream.c、Makefile、stereo-node.dtsi
├─ syn/     synth_core.tcl、synth_ip.tcl
├─ vivado/  build_bd.tcl（Zybo Z7-20 Block Design）、board/（Digilent Zybo Z7-20 board file）
└─ sw/      stereo_test.c（bare-metal 上板測試）、build_sw.tcl、run_board.tcl、run_board.py
```

## 參考資料

1. D. Scharstein and R. Szeliski, "A taxonomy and evaluation of dense two-frame stereo correspondence algorithms,"
   *International Journal of Computer Vision*, vol. 47, no. 1–3, pp. 7–42, 2002.（Tsukuba）
2. D. Scharstein and R. Szeliski, "High-accuracy stereo depth maps using structured light," in *Proc. IEEE CVPR*,
   2003, pp. 195–202.（Teddy、Cones）
3. R. Zabih and J. Woodfill, "Non-parametric local transforms for computing visual correspondence," in *Proc. ECCV*,
   1994, pp. 151–158.（Census 轉換）
