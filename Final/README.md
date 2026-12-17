# 期末專案：雙眼立體視覺深度估測加速器

以 FPGA 加速**立體匹配**（stereo matching）：由左右兩張影像求出每個像素的視差，再換算成距離。
平台為 Zybo Z7-20（Zynq-7000, XC7Z020），開發環境 Vivado 2018.2，Linux 4.9。

| 名詞 | 說明 |
|---|---|
| 立體匹配（stereo matching） | 替左圖的每個像素，在右圖找出同一個點的位置 |
| 視差 d（disparity） | 同一個點在左、右圖的水平位置差，單位為像素；越大表示越近 |
| D | 每個像素比對的候選位置數，固定為 128，因此 d = 0 ~ 127 |
| 視差圖（disparity map） | 每個像素的視差組成的影像；本文以紅橘色表示近、藍色表示遠 |
| 代價聚合（cost aggregation） | 將周圍 9 × 9 個像素的代價加總後再比較，降低雜訊影響 |
| 左右一致性檢查（left-right check） | 分別以左圖、右圖為基準各算一次，兩次視差相差超過 1 者視為不可靠 |
| Tsukuba、Teddy、Cones | Middlebury 的三組測試影像：石膏頭像與檯燈、泰迪熊與屋頂模型、彩色圓錐 |
| 正確視差（ground truth） | 資料集提供的標準答案，用於計算錯誤率 |
| 錯誤像素（bad pixel） | 與正確視差相差超過 1 像素的像素 |
| 參考模型（golden model） | 以 Python 撰寫、定義正確輸出的程式，硬體結果須與其逐像素相同 |
| NEON | ARM 的 SIMD 指令集，一個指令同時處理多筆資料 |

| 成果 | 數值 |
|---|---|
| 速度（Teddy 450 × 375，D = 128） | FPGA 1.24 ms；ARM 一般 C 862.9 ms（**約 700 倍**）、ARM NEON 最佳化 127.4 ms（**約 100 倍**） |
| 正確性 | Tsukuba、Teddy、Cones 上板結果與參考模型**逐像素相同** |
| 匹配品質（Teddy，D = 128） | 9 × 9 代價聚合使錯誤像素由 56.1 % 降為 **17.5 %**，處理時間只增加 1 % |
| 即時系統 | 兩台 USB 攝影機 320 × 240，約 30 對 / 秒，HDMI 顯示視差圖與距離 |
| 資源（整個系統，含 HDMI） | LUT 40.8 %、FF 22.2 %、BRAM 59.3 %、DSP 1.4 % |

![Teddy 視差結果](result/teddy_result.png)

Teddy 影像 [[2]](#ref-2)（450 × 375，D = 128）。上排為輸入影像與資料集提供的正確視差；下排為計算結果，聚合後錯誤像素由 56.1 % 降為 17.5 %。
下排左、中與 FPGA 輸出逐像素相同；右圖再以左右一致性檢查去除兩次結果不一致的像素。

**目錄**：[1 規格](#1-規格specifications)｜[2 分析](#2-分析analysis)｜[3 設計](#3-設計design)｜[4 程式碼](#4-程式碼code)｜[5 驗證](#5-驗證verification)｜[進度](#進度)

---

## 1. 規格（Specifications）

### 1.1 問題定義

| 名詞 | 說明 |
|---|---|
| 焦距 f、基線 B（baseline） | 鏡頭焦距（以像素表示）、兩台相機的間距，用於將視差換算為距離 |

左、右兩台相機拍同一個場景，同一個點在兩張影像中的水平位置差稱為視差（disparity）d。物體越近，視差越大 [[4]](#ref-4)：

```
距離 Z = f × B / d        f：焦距（像素）　B：兩相機間距（基線，baseline）　d：視差（像素）
```

換算距離只需一次除法，困難在於求出 d：必須替左圖每個像素，在右圖找出同一個點的位置。這個步驟稱為立體匹配，是本專案的**加速對象**。

### 1.2 功能與效能規格

| 名詞 | 說明 |
|---|---|
| 校正（rectification） | 修正鏡頭變形並對齊左右影像，使同一個點落在同一列，只需水平搜尋 |
| clk / 像素 | 平均處理一個像素所需的時脈數，1.0 表示每個時脈完成一個 |
| UVC | USB 攝影機的標準協定 |

| 編號 | 項目 | 規格 |
|---|---|---|
| F1 | 立體匹配 | 輸入已校正（rectified）的 8-bit 灰階左右影像，輸出每個像素的視差（0 ~ 127）；可開啟 9 × 9 代價聚合、限制搜尋範圍 |
| F2 | AXI Master | 硬體自行從 DDR 讀取左右影像、寫回視差圖 |
| F3 | AXI Slave | CPU 設定位址與寬高、啟動、讀取狀態；完成或錯誤時發出中斷 |
| F4 | Linux 驅動程式 | `/dev/stereo`：配置 DMA 緩衝區、啟動硬體、等待中斷 |
| F5 | 攝影機輸入 | 兩台 USB 攝影機（UVC）連續擷取並校正，送入硬體 |
| F6 | 距離輸出 | 由視差換算距離，與視差圖一起由 HDMI 顯示 |
| P1 | 正確性 | 與參考模型（golden model）逐像素相同 |
| P2 | 處理速度 | ≤ 1.05 clk / 像素 |
| P3 | 時脈 | 150 MHz，最差時序餘裕（worst negative slack, WNS）≥ 0 |
| P4 | 即時性 | 640 × 360、30 fps：每張 ≤ 33 ms |
| P5 | 影像大小 | 寬 5 ~ 1280、高 ≥ 5 像素，執行時設定，一張最多 1 MB；開啟聚合時寬 ≤ 512 |
| P6 | 距離精度 | 0.4 ~ 2 m 誤差 ≤ 2 %（目標） |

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
| Hamming 距離 | 兩個編碼中不同的位元數 |
| 代價（cost） | 兩個像素的差異程度，越小越相似；此處為 Hamming 距離 |
| WTA（winner-take-all） | 從 128 個候選位置中選出代價最小者 |
| V4L2 | Linux 的影像擷取介面 |
| VDMA | 從 DDR 連續讀出畫面的 IP |

影像已校正時，同一個點必在同一列，因此左圖 (x, y) 只需和右圖同一列的 D 個候選位置比較，本專案 D = 128。
640 × 360 一張需 230,400 × 128 = 2,949 萬次比對，30 fps 為**每秒 8.8 億次**。

**Profiling：立體匹配內部**　以 [`driver/stereo_prof.c`](driver/stereo_prof.c) 在 ARM（單執行緒，`-O2`）逐步計時，Teddy 450 × 375，
結果與參考模型逐像素相同：

| 步驟 | 一般 C | NEON | 對應硬體 |
|---|---|---|---|
| Census | 126.5 ms（7.1 %） | 12.2 ms（2.4 %） | `census5x5` ×2 |
| Hamming | 700.8 ms（39.3 %） | 49.5 ms（9.6 %） | `hamming24` ×128 |
| 9 × 9 代價聚合 | 746.3 ms（41.9 %） | 329.0 ms（64.0 %） | `cost_aggr9` |
| WTA | 209.1 ms（11.7 %） | 123.3 ms（24.0 %） | `wta` |
| 合計 | 1,782.6 ms | 513.9 ms | **1.20 ms**（1,485 倍、428 倍） |
| 合計（不聚合） | 996.7 ms | 127.4 ms | **1.19 ms**（838 倍、107 倍） |

本程式為了分開計時，先把代價寫入記憶體，因此不聚合時比 `stereo_app -s`（862.9 ms，邊算邊比較）慢。
Hamming、聚合、WTA 都要對每個像素重複 128 次，佔一般 C 時間的 93 %，是主要加速對象；硬體將 128 份平行展開，四個步驟以管線同時進行。

**Profiling：整個系統**　320 × 240、一對影像，左右各匹配一次，各步驟耗時：

| 步驟 | 匹配用一般 C | 匹配用 NEON | 匹配用 FPGA（本專案） |
|---|---|---|---|
| 立體匹配 ×2 | 1,569 ms（97 %） | 434 ms（91 %） | **1.1 ms（2 %）** |
| 資料複製、翻轉、驅動程式 | — | — | 2.5 ms |
| 影像校正 | 8.6 ms | 8.6 ms | 8.6 ms |
| 一致性檢查、距離 | 3.5 ms | 3.5 ms | 3.5 ms |
| 顯示處理、畫面合成 | 33.3 ms | 33.3 ms | 33.3 ms |

匹配以外的步驟為板子上即時系統 450 對影像的平均；前兩欄由各步驟時間組合而成。即使使用 NEON，匹配仍超過畫格週期 33.3 ms 的 10 倍。
改用 FPGA 後，其餘步驟由兩個 CPU 核心重疊執行，系統可達約 30 對 / 秒。

**軟硬體分工**

| 步驟 | 執行者 | 理由 |
|---|---|---|
| 擷取影像、配對 | ARM | 需要 USB 與 V4L2 驅動程式，流程控制多、運算少 |
| 影像校正 | ARM | 每像素只算一次，兩個核心 8.6 ms 可完成；查表大小隨影像改變 |
| 立體匹配（含代價聚合） | **FPGA（`stereo_ip`）** | 每像素重複 128 次、運算規則固定、只用整數加法與比較，可完全平行 |
| 一致性檢查、距離、顯示處理 | ARM | 運算量小或規則常調整，軟體修改容易 |
| HDMI 輸出 | FPGA（VDMA） | 像素時脈固定為 40 MHz，不可中斷 |

### 2.2 演算法

替每個像素算出描述周圍紋理的特徵碼，再找出右圖中特徵碼最相似的位置。各步驟只用比較器與加法器，不需乘法器，適合硬體實作 [[5]](#ref-5)。
逐位元定義見參考模型 [`model/stereo_golden.py`](model/stereo_golden.py)。

**步驟 1：Census 轉換（特徵碼）[[3]](#ref-3)**　取 5 × 5 視窗，24 個鄰居依序與中心比較，比中心暗記 1，否則記 0。例（中心值 100）：

```
 灰階值                     比較結果（● 為中心）
 90 120 100  80 130         1 0 0 1 0
110  95 105 140  70         0 1 0 0 1
 60 100 [100] 99 101   →    1 0  ●  1 0       特徵碼 = 1001 0010 0110 1001 0001 0010（0x926912）
130  85 100 100 115         0 1 0 0 0
 50 200 100  97 100         1 0 0 1 0
```

特徵碼只記錄亮暗關係，左右相機曝光不同時仍可比對。

**步驟 2：匹配代價（matching cost）**　左圖 (x, y) 與右圖 (x − d, y) 的特徵碼做 XOR，計算 1 的個數（Hamming 距離），越小越相似：

```
C(d) = popcount( CL(x, y) XOR CR(x − d, y) )      d = 0 … 127
例：0x926912 XOR 0x926B12 = 0x000200 → C(d) = 1（只有 1 個 bit 不同）
```

**步驟 3：代價聚合（cost aggregation，可開關）**　單一像素的代價容易受雜訊影響。對每個 d，將周圍 9 × 9 個像素的代價加總，
假設相鄰像素的距離相近，雜訊會互相抵消：

```
A(x, y, d) = Σ C(x + i, y + j, d)      i, j = −4 … 4
```

直接計算每個 d 需 81 個加數；硬體先求直向 9 列的和 V(x)，橫向再用 A(x) = A(x − 1) + V(x) − V(x − 9) 更新，
橫向每個像素只需一次加法與一次減法。

**步驟 4：取最小值（winner-take-all, WTA）**　代價最小的 d 即為視差，同分時取較小的 d：

```
d    :  0  1  2  3  4  5  6  7
C(d) : 12 10  7  1  6  1  9 11      → 視差 = 3
```

四周 2 個像素無法取完整視窗，視差輸出 0。

**稠密（dense）與稀疏（sparse）**：稀疏做法只比對數百至數千個特徵點，CPU 即可處理，但只有這些點有深度。
本專案為稠密做法，**每個像素都計算並比對特徵碼**，得到完整深度圖，運算量因此超出 CPU 能力。

### 2.3 匹配品質

| 名詞 | 說明 |
|---|---|
| DLIM | 搜尋上限，只比較 d ≤ DLIM；0 表示不限制 |
| 遮蔽區（occlusion） | 只有一台相機看得到的區域，沒有對應點可找 |
| Middlebury | 公開的立體視覺資料集，提供左右影像與正確視差 [[1]](#ref-1)[[2]](#ref-2) |

以 Middlebury 資料集 [[1]](#ref-1)[[2]](#ref-2) 的正確視差評估，數值為誤差大於 1 像素的比例（bad pixel %，越低越好）：

| 影像 | D | 不做代價聚合 | 9 × 9 代價聚合 |
|---|---|---|---|
| Tsukuba 384 × 288 | 16 | 41.4 % | 12.1 % |
| Tsukuba 384 × 288 | 128 | 53.9 % | 14.3 % |
| Teddy 450 × 375 | 64 | 53.5 % | 17.3 % |
| Teddy 450 × 375 | 128 | 56.1 % | 17.5 % |
| Cones 450 × 375 | 64 | 44.7 % | 14.4 % |
| Cones 450 × 375 | 128 | 47.2 % | 14.7 % |

聚合將錯誤率降到約三分之一以下。候選位置越多越容易配錯，因此硬體另提供搜尋上限 DLIM：場景沒有很近的物體時，
只比較 d ≤ DLIM。其餘錯誤集中在遮蔽區（只有一台相機看得到）與無紋理區（如白牆）。

### 2.4 距離精度

| 名詞 | 說明 |
|---|---|
| 次像素內插（sub-pixel interpolation） | 估計小數視差，以提高距離精度（本專案未實作） |

公式 Z = f × B / d 本身是幾何關係，誤差來自 f、B（以棋盤格校正 [[9]](#ref-9) 求得）與 d（整數，有 ±0.5 像素的量化誤差）。
視差量化造成的距離誤差為 ΔZ ≈ 0.5 × Z² / (f × B) [[8]](#ref-8)。以校正結果 f = 416 像素、B = 7.46 cm（320 × 240）計算：

| 距離 Z | 視差 d | 量化誤差 | 相對誤差 |
|---|---|---|---|
| 0.5 m | 62.1 | ±0.4 cm | ±0.8 % |
| 1 m | 31.0 | ±1.6 cm | ±1.6 % |
| 2 m | 15.5 | ±6.4 cm | ±3.2 % |

越近越準。整數視差在約 1.2 m 內可達 2 %；要在 2 m 達到規格 P6，需提高影像解析度或加入次像素內插（sub-pixel interpolation）。

### 2.5 系統拆解（Breakdown）

![Breakdown](Final_diagram/Breakdown.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/Breakdown.drawio.png)

---

## 3. 設計（Design）

圖檔在 [`Final_diagram/`](Final_diagram/)。3.1 ~ 3.4 為 `stereo_ip` 基本架構（不含代價聚合），整個系統（雙攝影機、代價聚合、HDMI）的設計圖見 3.9。
`*.drawio.png` 可用 draw.io 開啟編輯，AOV 為 [AoV-Studio](https://github.com/AIIAStudents/AoV-Studio) 專案。

### 3.1 電路圖（方塊圖）

| 名詞 | 說明 |
|---|---|
| PingPong 緩衝 | 兩個記憶體區塊（bank）輪流寫入與讀出，寫滿即交換 |

DDR → `ddr_reader` → PingPong（左、右）→ `stereo_core` → PingPong（輸出）→ `ddr_writer` → DDR。虛線為反向的流量控制訊號。

![電路圖_方塊圖](Final_diagram/電路圖_方塊圖.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E9%9B%BB%E8%B7%AF%E5%9C%96_%E6%96%B9%E5%A1%8A%E5%9C%96.drawio.png)

| 模組 | 功能 |
|---|---|
| [`stereo_regs`](rtl/stereo_regs.vhd) | AXI4-Lite 暫存器、中斷 |
| [`ddr_reader`](rtl/ddr_reader.vhd) | AXI4 讀取 Master，左右圖輪流，每次一個 burst（連續傳輸 32 word = 256 像素） |
| [`pingpong_buf`](rtl/pingpong_buf.vhd) ×3 | 兩個 bank 輪流讀寫，吸收 DDR 延遲，使運算核心不因等資料而停頓 |
| [`stereo_core`](rtl/stereo_core.vhd) | 立體匹配管線，每 clk 一個像素 |
| [`ddr_writer`](rtl/ddr_writer.vhd) | AXI4 寫入 Master，最後一個 word 以 WSTRB 只寫有效 byte |
| [`stereo_ip`](rtl/stereo_ip.vhd) | 頂層，含 word 與像素的拆裝（unpack / pack）、效能計數器 |

| 設計取捨 | 選擇 | 理由 |
|---|---|---|
| 平行度 | 128 個代價同時計算 | 速度不隨 D 下降，面積隨 D 線性增加 |
| 記憶體 | 影像放 DDR，PL 只存 4 列 | 1280 × 720 一張 7.4 Mbit，超過 XC7Z020 的 BRAM（約 4.9 Mbit） |

### 3.2 AOV：運算核心管線

| 名詞 | 說明 |
|---|---|
| line buffer | 以 BRAM 儲存前 4 列像素，組成 5 × 5 視窗 |

每個節點標示延遲 L 與啟動間隔 II（clk）。圖為基本管線，共 14 clk；實際 RTL 在 WTA 前多一級暫存器（共 15 clk），
開啟聚合時再經過 `cost_aggr9`（6 clk）。每 clk 輸出一個視差，不受管線長度影響。

![AOV](Final_diagram/AOV.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/AOV.png)

| 管線級 | 延遲 | 對應演算法 |
|---|---|---|
| [`line_buffer5`](rtl/line_buffer5.vhd) ×2 → 5 × 5 視窗 | 2 clk | 取得視窗內 25 個像素 |
| [`census5x5`](rtl/census5x5.vhd) ×2 | 1 clk | 步驟 1 |
| 右圖特徵碼延遲線 | 1 clk | 保存 x − 0 … x − 127 的特徵碼 |
| [`hamming24`](rtl/hamming24.vhd) ×128 | 2 clk | 步驟 2 |
| [`cost_aggr9`](rtl/cost_aggr9.vhd)（可開關） | 6 clk | 步驟 3 |
| [`wta`](rtl/wta.vhd)（輸入暫存 + 7 層比較樹） | 8 clk | 步驟 4 |
| FIFO + 輸出排序器 | 1 clk | 邊界補 0，依序輸出 |

### 3.3 FSM：DDR 讀寫

`ddr_reader` 為 S_IDLE → S_ARB（選左或右）→ S_ADDR → S_DATA；`ddr_writer` 多一個 S_RESP 等待寫入回應。

![FSM](Final_diagram/FSM.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/FSM.drawio.png)

### 3.4 Timespec：寫入最後一個 burst

6 × 5 影像 = 30 byte = 4 word，最後一個 word 只有 6 byte 有效（WSTRB = 0x3F）；T6 時 wready = 0，資料保持不變。

![Timespec](Final_diagram/Timespec.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/Timespec.drawio.png)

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
| 0x3C | AGG | R / W | bit 16 = 開啟聚合、bit 30:24 = 搜尋上限 DLIM（0 = 不限制）；唯讀：bit 23:20 = 視窗 9、bit 15:0 = 聚合最大寬度 512 |

### 3.6 驅動程式 API（`/dev/stereo`）

| API | 輸入 | 輸出 | 說明 |
|---|---|---|---|
| `mmap` | 長度 ≤ 3 MB | 左圖、右圖、視差圖緩衝區（各 1 MB） | 應用程式直接讀寫 DMA 緩衝區，不需複製到核心 |
| `ioctl(STEREO_IOC_INFO)` | — | D、最大寬度、緩衝區大小 | 查詢硬體參數 |
| `ioctl(STEREO_IOC_RUN)` | 寬、高、逾時 | 狀態、效能計數器 | 啟動後睡眠，由中斷喚醒；參數錯誤回 `EINVAL`，逾時回 `ETIMEDOUT` |

程式流程：`open` → `mmap` → 寫入左右圖 → `ioctl(RUN)` → 讀出視差圖，範例見 [`driver/stereo_app.c`](driver/stereo_app.c)。

聚合與搜尋上限由應用程式直接寫 AGG 暫存器（[`driver/stereo_agg.h`](driver/stereo_agg.h)），`ioctl` 介面不變。

### 3.7 代價聚合 [`cost_aggr9`](rtl/cost_aggr9.vhd)

| 部分 | 做法 |
|---|---|
| 直向 9 列 | BRAM 存前 8 列、128 個 d 的代價，每 clk 整行讀出、加總後下移一列寫回 |
| 橫向 9 行 | 128 個累加器，A(x) = A(x − 1) + V(x) − V(x − 9) |
| 影像邊界 | 影像外與四周 2 像素的代價視為 0 |
| 收尾 | 輸入結束後再推進 4W + 4 個空位置，送出最後 4 列的結果 |
| 時序 | 使用 BRAM 輸出暫存器、加法分級；扇出大的控制訊號每 8 個 d 複製一份 |

### 3.8 雙攝影機系統（[`driver/stereo_cam.c`](driver/stereo_cam.c)）

| 名詞 | 說明 |
|---|---|
| rgb2dvi | 將 RGB 轉為 HDMI 訊號（TMDS）的 IP |

| 步驟 | 執行者 | 方法 |
|---|---|---|
| 1. 擷取 | ARM | 兩台 USB 攝影機依時間戳配對，相差超過半個畫格週期即不採用 |
| 2. 校正 | ARM | 依棋盤格校正 [[9]](#ref-9) 產生的查表，以雙線性內插取樣（[`calib/`](calib/)） |
| 3. 立體匹配 | FPGA | 以左圖為基準計算視差 |
| 4. 左右一致性檢查 | FPGA + ARM | 再以右圖為基準計算一次，兩次結果相差超過 1 像素者視為不可靠 [[4]](#ref-4) |
| 5. 距離 | ARM | 取畫面中央區域視差的主要峰值，換算 Z = f × B / d |
| 6. 顯示處理（`-E`，[`driver/refine.c`](driver/refine.c)） | ARM（NEON） | 時間濾波 → 去除小雜點 → 補洞 → 依左影像亮度修正邊緣；補上的值只供顯示，距離只採用通過一致性檢查的像素 |
| 7. 顯示 | ARM + FPGA | 寫入 DDR 畫面緩衝區（左影像、視差疊左影像、FPGA 原始視差、處理後視差），經 VDMA → rgb2dvi → HDMI，800 × 600 @ 60 Hz |

HDMI 畫面上方的數值：

| 顯示 | 意義 |
|---|---|
| Z | 中央方框內物體的距離 |
| D … PX | 中央方框的視差（此處的 D 為量測值，不是候選位置數 128） |
| IN | 方框內視差接近主要峰值的比例，越高表示距離越可信 |
| LR | 通過左右一致性檢查的像素比例 |
| FPS、HW | 每秒處理的影像對數、每對影像的匹配階段時間（含資料複製與一致性檢查） |

HDMI 畫面緩衝區位於 0x3F000000，需在 device tree 以 `reserved-memory` 保留 16 MB。

### 3.9 整個系統的設計圖

**Breakdown**

![系統 Breakdown](Final_diagram/系統_Breakdown.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_Breakdown.drawio.png)

**方塊圖**　影像經 USB 進入 DDR，`stereo_ip` 由 HP0 讀寫，VDMA 由 HP1 讀出畫面緩衝區並輸出到 HDMI。

![系統方塊圖](Final_diagram/系統_方塊圖.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_%E6%96%B9%E5%A1%8A%E5%9C%96.drawio.png)

**FSM**　主迴圈負責量測，顯示由另一條 thread 執行，兩者以「最新影像」交換，顯示較慢時不影響量測。

![系統 FSM](Final_diagram/系統_FSM.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_FSM.drawio.png)

**Timespec**　板子實測 450 對影像的平均時間；START、BUSY、irq 的起點為示意。

![系統 Timespec](Final_diagram/系統_Timespec.drawio.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_Timespec.drawio.png)

**AOV**　L、II 的單位為 0.1 ms；II = 333 即畫格週期 33.3 ms。

![系統 AOV](Final_diagram/系統_AOV.png)
🔍 [看大圖](https://raw.githubusercontent.com/shj-F115112128/SOC_Practice/master/Final/Final_diagram/%E7%B3%BB%E7%B5%B1_AOV.png)

---

## 4. 程式碼（Code）

```
Final/
├─ model/          參考模型、測試向量產生
├─ data/           Middlebury 影像（*_L、*_R）、正確視差（*_gt）、參考模型輸出（*_disp*）
├─ rtl/            VHDL 設計
├─ sim/            testbench、AXI 記憶體模型、run_all.py、run_*.bat
├─ syn/            合成腳本
├─ vivado/         Zybo Z7-20 Block Design
├─ sw/             bare-metal 上板測試
├─ driver/         Linux 驅動程式、應用程式（stereo_app、stereo_prof、cam_stream、stereo_cam、calib_cam）
├─ calib/          雙攝影機棋盤格校正、校正查表產生
├─ linux/          UVC 攝影機驅動程式模組
├─ Final_diagram/  設計圖
└─ result/         視差結果圖
```

```
# 參考模型、模擬、合成（Vivado 2018.2，Python 3 + numpy、Pillow）
python model/stereo_golden.py run teddy --aggr
python sim/run_all.py                                       # 全部 RTL 模擬；--quick 只跑單元測試與小影像
cd syn && vivado -mode batch -source synth_ip.tcl -tclargs 128 6.667

# bare-metal 上板（於 Final/ 執行，<build> 為輸出資料夾）
vivado -mode batch -source vivado/build_bd.tcl -tclargs <build>
xsct sw/build_sw.tcl <build>/sw <build>/stereo_zybo.hdf
python model/stereo_golden.py bin teddy <build>/board_data 128
python sw/run_board.py <build> teddy --com COM4

# Linux（板子上）
insmod stereo.ko
./stereo_app run teddy_L.bin teddy_R.bin out.bin -w 450 -h 375 -e teddy_d128_exp.bin -n 2 -s
./stereo_prof teddy_L.bin teddy_R.bin -w 450 -h 375 -A -N          # 軟體 profiling（-A 聚合、-N NEON）
insmod videobuf2-vmalloc.ko; insmod uvcvideo.ko
./cam_stream -d /dev/video0 -w 640 -h 360 -f 30 -n 300 -x

# 雙攝影機 + HDMI（需含 HDMI 的 bitstream；rgb2dvi 取自 Digilent vivado-library v2018.2-1）
vivado -mode batch -source vivado/build_bd_hdmi.tcl -tclargs <build> 150 <vivado-library>
python calib/stereo_calib.py <校正照片資料夾> -o <輸出資料夾>      # 產生 rect.bin
./stereo_cam -m rect.bin -H -C -E -A                              # 板子上：HDMI、一致性檢查、顯示處理、9 × 9 聚合
```

---

## 5. 驗證（Verification）

### 5.1 規格對照

| 名詞 | 說明 |
|---|---|
| 空拍 | 匯流排上沒有資料傳輸的 clk，模擬時隨機插入，測試硬體能否正確等待 |

| 規格 | 驗證方法 | 期待值 | 量測值 | 結果 |
|---|---|---|---|---|
| F1、P1 正確性 | 模擬、bare-metal、Linux，與參考模型比對 | 0 像素不同 | 三張影像，開啟與關閉聚合皆 0 像素不同 | PASS |
| F2 AXI Master | 記憶體加入延遲與 20 % 隨機空拍 | 結果正確、不寫到範圍外 | 逐 byte 相同 | PASS |
| F3 AXI Slave、中斷 | 暫存器 testbench、上板錯誤路徑 | 錯誤設定回報 CFG_ERR | 正確，且可恢復執行 | PASS |
| F4 驅動程式 | `stereo_app` 連跑，並與 ARM 軟體比對 | 0 像素不同 | 0 像素不同 | PASS |
| F5 攝影機輸入 | 單台 640 × 360（`cam_stream`）、雙台 320 × 240（`stereo_cam`） | 約 30 fps | 單台 29.8 fps、雙台約 30 對 / 秒 | PASS |
| P2 處理速度 | 上板效能計數器 | ≤ 1.05 clk / 像素 | 不聚合 1.006 ~ 1.008、聚合 1.017 ~ 1.023 | PASS |
| P3 時脈 | 佈局繞線後時序 | WNS ≥ 0 | 整個系統（含聚合、HDMI）+0.225 ns，實際時脈 142.857 MHz | PASS |
| P4 即時性 | 640 × 360 硬體時間 | ≤ 33 ms | 1.68 ms（不聚合） | PASS |
| P5 影像大小 | 不同寬高、非法寬高 | 合法正確、非法回報 | 40 × 24 ~ 640 × 360 正確；WIDTH = 4 回報 CFG_ERR | PASS（已測範圍） |
| F6 距離輸出 | HDMI 顯示 | 距離隨畫面更新 | 可顯示，準確度見 P6 | 功能完成 |
| P6 距離精度 | 捲尺實測 0.5、1、2 m | 誤差 ≤ 2 % | — | 待測 |

### 5.2 模擬

`python sim/run_all.py` 依序執行下列腳本，列出每項 PASS / FAIL。測試流程：參考模型產生輸入與期待值 → testbench 送入 RTL → 逐筆自動比對。

| 腳本（`sim/`） | 對象 | 測試內容 | 模擬次數 | 結果 |
|---|---|---|---|---|
| `run_units.bat` | `census5x5`、`hamming24`、`wta` | 各 2000 組參考模型向量 | 5 | PASS |
| `run_pingpong.bat` | `pingpong_buf` | 讀寫兩端隨機停頓，BANK = 1、2、16、64 | 4 | PASS |
| `run_regs.bat` | `stereo_regs` | 讀寫、W1C、中斷遮罩、錯誤設定、聚合設定 | 1 | PASS |
| `run_reader.bat` | `ddr_reader` | burst 長度 8 ~ 64、20 % 隨機空拍 | 5 | PASS |
| `run_writer.bat` | `ddr_writer` | burst 長度 8 ~ 64、20 % 隨機空拍、最後 word 不足 8 byte | 4 | PASS |
| `run_core.bat` | `stereo_core` | Tsukuba、Teddy、Cones 整張影像，隨機空拍與輸出停頓 | 5 | 逐像素相同 |
| `run_aggr.bat` | `stereo_core` + 聚合 | 同上，Cones 另設 DLIM = 47 | 4 | 逐像素相同 |
| `run_ip.bat` | `stereo_ip` | AXI 記憶體模型，Tsukuba、Teddy、Teddy + 聚合（DLIM = 63），每組連跑 2 次 | 4 | 逐像素相同 |

在 `ddr_writer`、`stereo_regs` 中逐一植入 12 種錯誤，testbench 全部測出，確認測試有效（突變測試，mutation testing）。

### 5.3 上板結果

| 名詞 | 說明 |
|---|---|
| 孤立雜點 | 視差與周圍 5 × 5 中值相差超過 2 的像素；用於沒有正確視差的實拍影像 |

| 影像（D = 128） | 聚合 | 與參考模型比對 | clk 數 | clk / 像素 | 硬體時間 |
|---|---|---|---|---|---|
| Tsukuba 384 × 288 | 無 | 0 像素不同 | 111,559 | 1.008 | 0.78 ms |
| Teddy 450 × 375 | 無 | 0 像素不同 | 169,831 | 1.006 | 1.19 ms |
| Cones 450 × 375 | 無 | 0 像素不同 | 169,831 | 1.006 | 1.19 ms |
| Tsukuba 384 × 288 | 9 × 9 | 0 像素不同 | 113,104 | 1.023 | 0.79 ms |
| Teddy 450 × 375 | 9 × 9 | 0 像素不同 | 171,644 | 1.017 | 1.20 ms |
| Cones 450 × 375 | 9 × 9 | 0 像素不同 | 171,641 | 1.017 | 1.20 ms |
| Cones 450 × 375 | 9 × 9，DLIM = 47 | 0 像素不同 | 171,642 | 1.017 | 1.20 ms |

含驅動程式呼叫時，Teddy 一張約 1.24 ms。實拍場景（雙攝影機 320 × 240）的比較：

| 設定 | 孤立雜點 | 通過左右一致性檢查的像素 |
|---|---|---|
| 不聚合 | 57.0 % | 42 % |
| 9 × 9 聚合，DLIM = 48 | 7.5 % | 70 % |

孤立雜點為視差與其 5 × 5 中值相差超過 2 的像素比例；兩次拍攝相隔數秒。

顯示處理（板子實測，320 × 240）：HDMI 畫面中前後兩次擷取顏色明顯改變的像素，由未加時間濾波的 7 ~ 8 % 降為 0.8 %，HDMI 更新率約 30 fps；輸出與 Python 參考模型逐像素相同。

PL 實際時脈為 142.857 MHz（PS 的 PLL 整數除頻結果）。運算核心只在開頭等第一批資料約 123 clk，之後不停頓。

### 5.4 功耗、效能、面積（PPA）

**效能：延遲（latency）與吞吐量**

| 項目 | 數值 |
|---|---|
| 運算管線延遲 | 15 clk（105 ns）；開啟聚合 21 clk，另需等待 4 列 + 4 像素 |
| 吞吐量 | 每 clk 1 個像素（含讀寫 DDR 平均 1.006 ~ 1.023 clk） |
| 一張影像延遲（9 × 9 聚合） | 320 × 240：0.55 ms；Teddy 450 × 375：1.20 ms |
| 系統延遲：取得一對影像 → 距離 | 15.8 ms |

**面積：各模組**（整個系統佈局繞線後，9 × 9 聚合、D = 128）

| 模組 | LUT | FF | BRAM（36 Kb） | DSP |
|---|---|---|---|---|
| `stereo_core` | 18,499 | 19,345 | 75.5 | 0 |
| `stereo_regs` | 231 | 187 | 0 | 0 |
| `ddr_reader`、`ddr_writer` | 300 | 252 | 0 | 0 |
| `pingpong_buf` ×3 | 160 | 102 | 3 | 0 |
| `stereo_ip` 頂層（unpack、pack、計數器） | 8 | 237 | 0 | 3 |
| HDMI（`vdma`、`vid_out`、`vtc`、`rgb2dvi`） | 1,546 | 2,256 | 4.5 | 0 |
| AXI Interconnect ×3 | 957 | 1,156 | 0 | 0 |

**記憶體分配**

| 種類 | 用量 | 用途 |
|---|---|---|
| FF | 23,572 個 | 管線暫存器、5 × 5 視窗、128 級特徵碼延遲線、累加器 |
| BRAM | 83 個（2,988 Kb） | 聚合的 8 列代價 71.5 個、line buffer 4 個、PingPong 3 個、HDMI 4.5 個 |
| DDR | DMA 緩衝區 3 MB + 畫面緩衝區 1.44 MB | 左圖、右圖、視差圖各 1 MB；HDMI 800 × 600 × 24 bit |

**不同設定的比較**　比較 D 的影響（不含聚合，單獨佈局繞線，150 MHz），以及聚合的代價（系統內的 `stereo_ip`，142.857 MHz）。括號為 XC7Z020 使用率：

| 項目 | 運算核心 D = 64 | 運算核心 D = 128 | `stereo_ip` D = 128 + 9 × 9 聚合 | 整個系統（含 HDMI） |
|---|---|---|---|---|
| WNS | +0.177 ns | +0.101 ns | — | +0.225 ns |
| LUT | 4,296（8.1 %） | 8,873（16.7 %） | 19,198（36.1 %） | 21,718（40.8 %） |
| FF | 3,879（3.6 %） | 7,143（6.7 %） | 20,123（18.9 %） | 23,572（22.2 %） |
| BRAM（36 Kb） | 4 | 4 | 78.5（56.1 %） | 83（59.3 %） |
| DSP | 0 | 0 | 3 | 3 |
| 動態功耗（Vivado 估計） | 0.032 W | 0.048 W | 0.457 W | 2.224 W（其中 PS 1.415 W） |

聚合是面積最大的部分（BRAM 71.5 個，存 8 列 × 128 個代價），換得錯誤率降到約三分之一，速度幾乎不變。
D 加倍時 LUT、FF 約加倍，BRAM 與處理速度不變。記憶體存取：Teddy 每張讀 1,320、寫 660 個 burst。

---

## 進度

| 項目 | 狀態 |
|---|---|
| `stereo_ip`（含 9 × 9 代價聚合、搜尋上限）：RTL、模擬、上板 | 完成 |
| Linux 驅動程式與應用程式 | 完成 |
| 雙攝影機 320 × 240、棋盤格校正、左右一致性檢查、HDMI 顯示 | 完成 |
| 設計圖（Breakdown、方塊圖、FSM、Timespec、AOV）：`stereo_ip` 與整個系統 | 完成 |
| ARM 軟體 profiling（一般 C、NEON） | 完成 |
| 距離精度實測（0.5、1、2 m） | 未開始 |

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
