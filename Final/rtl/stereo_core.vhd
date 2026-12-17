-- 立體視覺運算核心（串流）：左右像素 → 視差，演算法定義見 model/stereo_golden.py
--
--   介面：輸入、輸出都是 AXI4-Stream（tvalid / tready 交握，tuser = 影像第一個像素，tlast = 一列結束）
--   輸入：start 時鎖定 width、height；之後依 raster 順序接收 W*H 對左右像素
--   輸出：依 raster 順序送出 W*H 個 8-bit 視差，送完最後一個時 done 拉高 1 clk
--   輸入的 tuser / tlast 只用來檢查同步，像素位置以內部計數為準；位置不符時 sync_err 拉高
--
--   管線（每 clk 前進，不停頓）：
--     A 輸入計數 x, y → B line buffer 輸出一行 5 像素 → C 5x5 視窗移位 → D Census（左、右）
--     → E 右圖 census 延遲線 crs(d) = CR(xc-d) → G D 個 Hamming（2 clk）→ G+LOGD WTA → FIFO
--   視窗中心 (xc, yc) = (x-2, y-2)；中心在內部（2 <= xc <= W-3、2 <= yc <= H-3）⇔ 輸入 x >= 4、y >= 4
--   x - d < 2（右圖 census 無效）或 d 超過搜尋上限 dlim 時，cost 設為 31
--   只有內部像素的結果進 FIFO；輸出排序器依 (ox, oy) 決定：邊界送 0，內部從 FIFO 取
--   s_axis_tready 依 FIFO 剩餘空間決定，保證管線內的結果一定放得進 FIFO
--
--   代價聚合（aggr = 1，start 時鎖定，W <= AGG_W）：G 的 D 個 cost 改送 cost_aggr9，WTA 比較 9x9 加總後的 cost。
--   聚合中心比 cost 位置再晚 4 列 + 4 像素，輸入全部收完後內部再推進 4W + 4 個空位置（flush），
--   這些位置的 census 中心落在第 H-2 列以後（邊界或影像外），cost 視為 0。
--   每個結果都在某次接收（含 flush）後固定 clk 數產生，FIFO 空間檢查方式不變
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity stereo_core is
  generic (
    D     : positive := 128;    -- 視差數，2 的次方（專案定案 D = 128）
    MAX_W : positive := 1280;   -- 最大寬度（line buffer 深度），Pcam 1280×720
    AGG_W : positive := 512     -- 代價聚合的最大寬度（cost_aggr9 的 RAM 深度，2 的次方）
  );
  port (
    clk       : in  std_logic;
    rst       : in  std_logic;
    start     : in  std_logic;
    width     : in  unsigned(10 downto 0);
    height    : in  unsigned(10 downto 0);
    aggr      : in  std_logic;  -- 1 = 9x9 代價聚合（start 時鎖定）
    dlim      : in  unsigned(6 downto 0);  -- 搜尋上限：只比較 d <= dlim；0 = 不限制（start 時鎖定）
    busy      : out std_logic;
    done      : out std_logic;
    sync_err  : out std_logic;  -- 輸入 tuser / tlast 位置與 width、height 不符（黏住，start 時清除）
    -- 輸入 AXI4-Stream：tdata(7:0) = 左像素、tdata(15:8) = 右像素；tuser = 一張影像的第一個像素、tlast = 一列最後一個像素
    s_axis_tvalid : in  std_logic;
    s_axis_tready : out std_logic;
    s_axis_tdata  : in  std_logic_vector(15 downto 0);
    s_axis_tuser  : in  std_logic;
    s_axis_tlast  : in  std_logic;
    -- 輸出 AXI4-Stream：tdata = 視差；tuser、tlast 定義同輸入
    m_axis_tvalid : out std_logic;
    m_axis_tready : in  std_logic;
    m_axis_tdata  : out std_logic_vector(7 downto 0);
    m_axis_tuser  : out std_logic;
    m_axis_tlast  : out std_logic
  );
end entity;

architecture rtl of stereo_core is
  function log2c(n : positive) return natural is
    variable r : natural := 0;
  begin
    while 2**r < n loop r := r + 1; end loop;
    return r;
  end function;

  constant LOGD     : natural := log2c(D);
  constant CW       : positive := 5;
  constant AW       : positive := 12;                -- WTA 的 cost 寬度（聚合後最大 2511）
  constant INVALID  : unsigned(CW-1 downto 0) := to_unsigned(31, CW);
  constant TAG_LAT  : natural := 3 + LOGD;           -- E → WTA 輸出（Hamming 2 + WTA 輸入暫存 1 + LOGD）
  constant FIFO_D   : positive := 64;
  constant PIPE_MAX : natural := 24 + LOGD;          -- 管線內最多同時存在的結果數（含聚合 6 clk 與餘裕）

  -- 設定與狀態
  signal w_r, h_r   : natural range 0 to 2047 := 0;
  signal w_m1, h_m1 : natural range 0 to 2047 := 0;  -- width - 1、height - 1（先算好，縮短比較路徑）
  signal w_m3, h_m2 : natural range 0 to 2047 := 0;  -- width - 3、height - 2（輸出排序器的邊界判斷）
  signal aggr_r     : std_logic := '0';
  signal dlim_r     : unsigned(6 downto 0) := (others => '0');
  signal lim_ok     : std_logic_vector(0 to D-1) := (others => '1');   -- d 在搜尋上限內
  signal running    : std_logic := '0';

  -- A：輸入計數
  signal ix         : natural range 0 to 2047 := 0;
  signal iy         : natural range 0 to 2055 := 0;  -- flush 時到 H + 4
  signal in_done    : std_logic := '0';
  signal acc        : std_logic;                     -- 本 clk 接收一對像素
  signal flushing   : std_logic := '0';
  signal fl_cnt     : natural range 0 to 8195 := 0;
  signal fl_ok      : std_logic := '0';
  signal fl_acc     : std_logic;                     -- 本 clk 推進一個 flush 位置
  signal adv        : std_logic;                     -- acc 或 fl_acc：管線推進一個位置
  signal ready_i    : std_logic := '0';
  signal sync_err_i : std_logic := '0';

  -- B：line buffer 輸出
  signal colL, colR : std_logic_vector(39 downto 0);
  signal v_b        : std_logic;
  signal x_b        : natural range 0 to 2047 := 0;
  signal y_b        : natural range 0 to 2055 := 0;

  -- C：5x5 視窗
  type win_t is array (0 to 24) of std_logic_vector(7 downto 0);
  signal winL, winR : win_t := (others => (others => '0'));
  signal v_c, int_c : std_logic := '0';
  signal xc_c       : integer range -2 to 2047 := 0;
  signal winL_f, winR_f : std_logic_vector(199 downto 0);

  -- D：census
  signal cl_d, cr_d : std_logic_vector(23 downto 0);
  signal v_d, int_d : std_logic := '0';
  signal xc_d       : integer range -2 to 2047 := 0;
  signal vcL, vcR   : std_logic;

  -- E：延遲線
  type cen_arr is array (0 to D-1) of std_logic_vector(23 downto 0);
  signal crs        : cen_arr := (others => (others => '0'));
  -- 扇出大的訊號每 GS 個視差複製一份：視差 d 使用第 d / GS 份（dont_touch 避免合成時合併）
  constant GS       : positive := 32;
  constant NG       : positive := (D + GS - 1) / GS;
  type cl_arr is array (0 to NG-1) of std_logic_vector(23 downto 0);
  signal cl_e       : cl_arr := (others => (others => '0'));
  signal v_dg       : std_logic_vector(0 to NG-1) := (others => '0');   -- 與 v_d 相同
  attribute dont_touch : string;
  attribute dont_touch of cl_e : signal is "true";
  attribute dont_touch of v_dg : signal is "true";
  signal v_e, int_e : std_logic := '0';
  signal mask_e     : std_logic_vector(0 to D-1) := (others => '0');
  signal xc_e, xc_f : integer range -2 to 2047 := 0;

  -- G：Hamming 結果
  type dist_arr is array (0 to D-1) of unsigned(4 downto 0);
  signal dist_g     : dist_arr;
  signal hv         : std_logic_vector(0 to D-1);
  signal mask_f, mask_g : std_logic_vector(0 to D-1) := (others => '0');
  signal costs_g    : std_logic_vector(D*CW-1 downto 0);
  signal col_g      : natural range 0 to AGG_W-1 := 0;

  -- 代價聚合
  signal a_in_v     : std_logic;
  signal a_valid    : std_logic;
  signal a_int      : std_logic;
  signal a_costs    : std_logic_vector(D*AW-1 downto 0);
  signal int_ash    : std_logic_vector(1 to LOGD+1) := (others => '0');

  -- WTA 輸入、輸出與 tag
  signal costs_w    : std_logic_vector(D*AW-1 downto 0);
  signal valid_w    : std_logic;
  signal costs_wr   : std_logic_vector(D*AW-1 downto 0) := (others => '0');   -- WTA 輸入暫存
  signal valid_wr   : std_logic := '0';
  signal w_valid    : std_logic;
  signal w_disp     : unsigned(LOGD-1 downto 0);
  signal w_min      : unsigned(AW-1 downto 0);
  signal int_sh     : std_logic_vector(1 to TAG_LAT) := (others => '0');
  signal tag_w      : std_logic;

  -- FIFO
  type fifo_t is array (0 to FIFO_D-1) of std_logic_vector(7 downto 0);
  signal fifo       : fifo_t;
  signal f_wr, f_rd : natural range 0 to FIFO_D-1 := 0;
  signal f_cnt      : natural range 0 to FIFO_D := 0;
  signal push, pop  : std_logic;

  -- 輸出排序器
  signal ox, oy     : natural range 0 to 2047 := 0;
  signal out_on     : std_logic := '0';
  signal border     : std_logic := '1';              -- (ox, oy) 在四周 2 像素內（與 ox、oy 同時更新）
  signal ov         : std_logic;
  signal done_i     : std_logic := '0';
begin
  ---------------------------------------------------------------- A：輸入
  acc      <= s_axis_tvalid and ready_i;
  fl_acc   <= flushing and fl_ok;
  adv      <= acc or fl_acc;
  s_axis_tready <= ready_i;

  process (clk)
  begin
    if rising_edge(clk) then
      if rst = '1' then
        running <= '0'; in_done <= '1'; ix <= 0; iy <= 0; flushing <= '0';
      elsif start = '1' then
        w_r <= to_integer(width);  h_r <= to_integer(height);  aggr_r <= aggr;  dlim_r <= dlim;
        w_m1 <= to_integer(width) - 1;   h_m1 <= to_integer(height) - 1;   -- start 前已檢查寬高 >= 5
        w_m3 <= to_integer(width) - 3;   h_m2 <= to_integer(height) - 2;
        running <= '1'; in_done <= '0'; ix <= 0; iy <= 0; flushing <= '0';
        sync_err_i <= '0';
      else
        if acc = '1' then
          -- tuser 只能出現在 (0, 0)，tlast 只能出現在每列最後一個像素
          if (s_axis_tuser = '1') /= (ix = 0 and iy = 0) or (s_axis_tlast = '1') /= (ix = w_m1) then
            sync_err_i <= '1';
          end if;
          if ix = w_m1 then
            ix <= 0;
            if iy = h_m1 then
              in_done <= '1';
              if aggr_r = '1' then           -- 再推進 4W + 4 個位置，送出最後幾列的聚合結果
                flushing <= '1';
                fl_cnt   <= 4 * w_r + 4;
              end if;
            end if;
            iy <= iy + 1;
          else
            ix <= ix + 1;
          end if;
        end if;
        if fl_acc = '1' then
          if ix = w_m1 then
            ix <= 0;
            iy <= iy + 1;
          else
            ix <= ix + 1;
          end if;
          if fl_cnt = 1 then
            flushing <= '0';
          end if;
          fl_cnt <= fl_cnt - 1;
        end if;
        if done_i = '1' then
          running <= '0';
        end if;
      end if;
      -- FIFO 空間足夠容納管線內所有可能的結果才接收新像素
      if running = '1' and in_done = '0' and f_cnt < FIFO_D - PIPE_MAX
         and not (acc = '1' and ix = w_m1 and iy = h_m1) then
        ready_i <= '1';
      else
        ready_i <= '0';
      end if;
      if f_cnt < FIFO_D - PIPE_MAX and not (fl_acc = '1' and fl_cnt = 1) then
        fl_ok <= '1';
      else
        fl_ok <= '0';
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- B：line buffer
  -- flush 時寫進 line buffer 的像素無意義：只影響第 H-2、H-1 列（邊界）的 census
  lbL : entity work.line_buffer5 generic map (MAX_W) port map (clk, adv, ix, s_axis_tdata(7 downto 0), v_b, colL);
  lbR : entity work.line_buffer5 generic map (MAX_W) port map (clk, adv, ix, s_axis_tdata(15 downto 8), open, colR);

  process (clk)
  begin
    if rising_edge(clk) then
      if adv = '1' then
        x_b <= ix; y_b <= iy;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- C：視窗移位
  -- win(r*5 + c)：r = 0..4 對應 dy = -2..+2，c = 0..4 對應 dx = -2..+2；新的一行從 c = 4 進來
  process (clk)
  begin
    if rising_edge(clk) then
      v_c <= v_b;
      if v_b = '1' then
        for r in 0 to 4 loop
          for c in 0 to 3 loop
            winL(r*5+c) <= winL(r*5+c+1);
            winR(r*5+c) <= winR(r*5+c+1);
          end loop;
          winL(r*5+4) <= colL(8*r+7 downto 8*r);
          winR(r*5+4) <= colR(8*r+7 downto 8*r);
        end loop;
        xc_c <= x_b - 2;
        if x_b >= 4 and y_b >= 4 and y_b < h_r then int_c <= '1'; else int_c <= '0'; end if;
      end if;
    end if;
  end process;

  gen_flat : for k in 0 to 24 generate
    winL_f(8*k+7 downto 8*k) <= winL(k);
    winR_f(8*k+7 downto 8*k) <= winR(k);
  end generate;

  ---------------------------------------------------------------- D：census
  cenL : entity work.census5x5 port map (clk, v_c, winL_f, vcL, cl_d);
  cenR : entity work.census5x5 port map (clk, v_c, winR_f, vcR, cr_d);

  process (clk)
  begin
    if rising_edge(clk) then
      v_d <= v_c; v_dg <= (others => v_c); int_d <= int_c; xc_d <= xc_c;
    end if;
  end process;

  ---------------------------------------------------------------- E：右圖 census 延遲線
  process (clk)
  begin
    if rising_edge(clk) then
      v_e <= v_d;
      for d in 0 to D-1 loop
        if dlim_r = 0 or d <= dlim_r then lim_ok(d) <= '1'; else lim_ok(d) <= '0'; end if;
        if v_dg(d / GS) = '1' then
          if d = 0 then crs(d) <= cr_d; else crs(d) <= crs(d-1); end if;
          if xc_d >= d + 2 and lim_ok(d) = '1' then mask_e(d) <= '1'; else mask_e(d) <= '0'; end if;   -- x - d >= 2 才有效
        end if;
      end loop;
      for g in 0 to NG-1 loop
        if v_dg(g) = '1' then
          cl_e(g) <= cl_d;
        end if;
      end loop;
      if v_d = '1' then
        int_e <= int_d;
        xc_e  <= xc_d;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- F/G：Hamming × D
  gen_ham : for d in 0 to D-1 generate
    ham : entity work.hamming24 port map (clk, v_e, cl_e(d / GS), crs(d), hv(d), dist_g(d));
    costs_g(CW*d+CW-1 downto CW*d) <= std_logic_vector(dist_g(d)) when mask_g(d) = '1'
                                      else std_logic_vector(INVALID);
  end generate;

  process (clk)
  begin
    if rising_edge(clk) then
      mask_f <= mask_e;
      mask_g <= mask_f;
      xc_f   <= xc_e;
      -- cost 位置的行（與 G 級對齊）：xc = -2、-1 是上一列的第 W-2、W-1 行
      --（輸入第 0、1 個像素時，census 中心還在上一列）
      -- 非聚合模式時 W 可能超過 AGG_W，取低位元只為了不超出範圍，結果不使用
      if xc_f < 0 then col_g <= (xc_f + w_r) mod AGG_W; else col_g <= xc_f mod AGG_W; end if;
      int_sh(1) <= int_e and v_e;
      for i in 2 to TAG_LAT loop
        int_sh(i) <= int_sh(i-1);
      end loop;
    end if;
  end process;

  ---------------------------------------------------------------- 代價聚合
  a_in_v <= hv(0) and aggr_r;

  agg_i : entity work.cost_aggr9 generic map (D => D, MAX_W => AGG_W)
    port map (clk, a_in_v, col_g, int_sh(2), costs_g, a_valid, a_int, a_costs);

  process (clk)
  begin
    if rising_edge(clk) then
      int_ash(1) <= a_int and a_valid;
      for i in 2 to LOGD+1 loop
        int_ash(i) <= int_ash(i-1);
      end loop;
    end if;
  end process;

  ---------------------------------------------------------------- WTA
  -- 非聚合模式：5-bit cost 補 0 成 12 bit，大小順序不變
  gen_w : for d in 0 to D-1 generate
    costs_w(AW*d+AW-1 downto AW*d) <= a_costs(AW*d+AW-1 downto AW*d) when aggr_r = '1'
                                      else std_logic_vector(resize(unsigned(costs_g(CW*d+CW-1 downto CW*d)), AW));
  end generate;
  valid_w <= a_valid when aggr_r = '1' else hv(0);
  tag_w   <= int_ash(LOGD+1) when aggr_r = '1' else int_sh(TAG_LAT);

  process (clk)
  begin
    if rising_edge(clk) then
      costs_wr <= costs_w;
      valid_wr <= valid_w;
    end if;
  end process;

  wta_i : entity work.wta generic map (D => D, CW => AW)
    port map (clk, valid_wr, costs_wr, w_valid, w_disp, w_min);

  ---------------------------------------------------------------- FIFO
  push <= w_valid and tag_w;
  pop  <= ov and m_axis_tready and not border;

  process (clk)
  begin
    if rising_edge(clk) then
      if rst = '1' or start = '1' then
        f_wr <= 0; f_rd <= 0; f_cnt <= 0;
      else
        if push = '1' then
          fifo(f_wr) <= std_logic_vector(resize(w_disp, 8));
          f_wr <= (f_wr + 1) mod FIFO_D;
        end if;
        if pop = '1' then
          f_rd <= (f_rd + 1) mod FIFO_D;
        end if;
        if push = '1' and pop = '0' then
          f_cnt <= f_cnt + 1;
        elsif push = '0' and pop = '1' then
          f_cnt <= f_cnt - 1;
        end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- 輸出排序器
  ov     <= '1' when out_on = '1' and (border = '1' or f_cnt > 0) else '0';

  m_axis_tvalid <= ov;
  m_axis_tdata  <= (others => '0') when border = '1' else fifo(f_rd);
  m_axis_tuser  <= '1' when ox = 0 and oy = 0 else '0';
  m_axis_tlast  <= '1' when ox = w_m1 else '0';

  process (clk)
  begin
    if rising_edge(clk) then
      done_i <= '0';
      if rst = '1' then
        out_on <= '0'; ox <= 0; oy <= 0;
      elsif start = '1' then
        out_on <= '1'; ox <= 0; oy <= 0; border <= '1';
      elsif ov = '1' and m_axis_tready = '1' then
        if ox = w_m1 then
          ox <= 0;
          border <= '1';
          if oy = h_m1 then
            out_on <= '0';
            done_i <= '1';
          else
            oy <= oy + 1;
          end if;
        else
          ox <= ox + 1;
          -- 下一個位置 ox + 1 < 2 或 ox + 1 > W - 3，或目前列在上下邊界
          if ox < 1 or ox >= w_m3 or oy < 2 or oy >= h_m2 then border <= '1'; else border <= '0'; end if;
        end if;
      end if;
    end if;
  end process;

  done <= done_i;
  sync_err <= sync_err_i;
  busy <= running;
end architecture;
