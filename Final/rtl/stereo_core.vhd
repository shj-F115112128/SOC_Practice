-- 立體視覺運算核心（串流）：左右像素 → 視差，演算法定義見 model/stereo_golden.py
--
--   輸入：start 時鎖定 width、height；之後依 raster 順序接收 W*H 對左右像素（in_valid / in_ready 握手）
--   輸出：依 raster 順序送出 W*H 個 8-bit 視差（out_valid / out_ready 握手），送完最後一個時 done 拉高 1 clk
--
--   管線（每 clk 前進，不停頓）：
--     A 輸入計數 x, y → B line buffer 輸出一行 5 像素 → C 5x5 視窗移位 → D Census（左、右）
--     → E 右圖 census 延遲線 crs(d) = CR(xc-d) → G D 個 Hamming（2 clk）→ G+LOGD WTA → FIFO
--   視窗中心 (xc, yc) = (x-2, y-2)；中心在內部（2 <= xc <= W-3、2 <= yc <= H-3）⇔ 輸入 x >= 4、y >= 4
--   x - d < 2 的 d，cost 設為 31（右圖 census 無效）
--   只有內部像素的結果進 FIFO；輸出排序器依 (ox, oy) 決定：邊界送 0，內部從 FIFO 取
--   in_ready 依 FIFO 剩餘空間決定，保證管線內的結果一定放得進 FIFO
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity stereo_core is
  generic (
    D     : positive := 16;     -- 視差數，2 的次方
    MAX_W : positive := 1280    -- 最大寬度（line buffer 深度），Pcam 1280×720
  );
  port (
    clk       : in  std_logic;
    rst       : in  std_logic;
    start     : in  std_logic;
    width     : in  unsigned(10 downto 0);
    height    : in  unsigned(10 downto 0);
    busy      : out std_logic;
    done      : out std_logic;
    -- 輸入串流
    in_valid  : in  std_logic;
    in_ready  : out std_logic;
    in_l      : in  std_logic_vector(7 downto 0);
    in_r      : in  std_logic_vector(7 downto 0);
    -- 輸出串流
    out_valid : out std_logic;
    out_ready : in  std_logic;
    out_disp  : out std_logic_vector(7 downto 0)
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
  constant INVALID  : unsigned(CW-1 downto 0) := to_unsigned(31, CW);
  constant TAG_LAT  : natural := 2 + LOGD;           -- E → WTA 輸出
  constant FIFO_D   : positive := 64;
  constant PIPE_MAX : natural := 16 + LOGD;          -- 管線內最多同時存在的結果數（含餘裕）

  -- 設定與狀態
  signal w_r, h_r   : natural range 0 to 2047 := 0;
  signal running    : std_logic := '0';

  -- A：輸入計數
  signal ix, iy     : natural range 0 to 2047 := 0;
  signal in_done    : std_logic := '0';
  signal acc        : std_logic;                     -- 本 clk 接收一對像素
  signal ready_i    : std_logic := '0';

  -- B：line buffer 輸出
  signal colL, colR : std_logic_vector(39 downto 0);
  signal v_b        : std_logic;
  signal x_b, y_b   : natural range 0 to 2047 := 0;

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
  signal cl_e       : std_logic_vector(23 downto 0) := (others => '0');
  signal v_e, int_e : std_logic := '0';
  signal mask_e     : std_logic_vector(0 to D-1) := (others => '0');

  -- G：Hamming 結果
  type dist_arr is array (0 to D-1) of unsigned(4 downto 0);
  signal dist_g     : dist_arr;
  signal hv         : std_logic_vector(0 to D-1);
  signal mask_f, mask_g : std_logic_vector(0 to D-1) := (others => '0');
  signal costs_g    : std_logic_vector(D*CW-1 downto 0);

  -- WTA 輸出與 tag
  signal w_valid    : std_logic;
  signal w_disp     : unsigned(LOGD-1 downto 0);
  signal w_min      : unsigned(CW-1 downto 0);
  signal int_sh     : std_logic_vector(1 to TAG_LAT) := (others => '0');

  -- FIFO
  type fifo_t is array (0 to FIFO_D-1) of std_logic_vector(7 downto 0);
  signal fifo       : fifo_t;
  signal f_wr, f_rd : natural range 0 to FIFO_D-1 := 0;
  signal f_cnt      : natural range 0 to FIFO_D := 0;
  signal push, pop  : std_logic;

  -- 輸出排序器
  signal ox, oy     : natural range 0 to 2047 := 0;
  signal out_on     : std_logic := '0';
  signal border     : std_logic;
  signal ov         : std_logic;
  signal done_i     : std_logic := '0';
begin
  ---------------------------------------------------------------- A：輸入
  acc      <= in_valid and ready_i;
  in_ready <= ready_i;

  process (clk)
  begin
    if rising_edge(clk) then
      if rst = '1' then
        running <= '0'; in_done <= '1'; ix <= 0; iy <= 0;
      elsif start = '1' then
        w_r <= to_integer(width);  h_r <= to_integer(height);
        running <= '1'; in_done <= '0'; ix <= 0; iy <= 0;
      else
        if acc = '1' then
          if ix = w_r - 1 then
            ix <= 0;
            if iy = h_r - 1 then
              in_done <= '1';
            else
              iy <= iy + 1;
            end if;
          else
            ix <= ix + 1;
          end if;
        end if;
        if done_i = '1' then
          running <= '0';
        end if;
      end if;
      -- FIFO 空間足夠容納管線內所有可能的結果才接收新像素
      if running = '1' and in_done = '0' and f_cnt < FIFO_D - PIPE_MAX
         and not (acc = '1' and ix = w_r - 1 and iy = h_r - 1) then
        ready_i <= '1';
      else
        ready_i <= '0';
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- B：line buffer
  lbL : entity work.line_buffer5 generic map (MAX_W) port map (clk, acc, ix, in_l, v_b, colL);
  lbR : entity work.line_buffer5 generic map (MAX_W) port map (clk, acc, ix, in_r, open, colR);

  process (clk)
  begin
    if rising_edge(clk) then
      if acc = '1' then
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
        if x_b >= 4 and y_b >= 4 then int_c <= '1'; else int_c <= '0'; end if;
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
      v_d <= v_c; int_d <= int_c; xc_d <= xc_c;
    end if;
  end process;

  ---------------------------------------------------------------- E：右圖 census 延遲線
  process (clk)
  begin
    if rising_edge(clk) then
      v_e <= v_d;
      if v_d = '1' then
        crs(0) <= cr_d;
        for d in 1 to D-1 loop
          crs(d) <= crs(d-1);
        end loop;
        cl_e  <= cl_d;
        int_e <= int_d;
        for d in 0 to D-1 loop            -- x - d >= 2 才有效
          if xc_d - d >= 2 then mask_e(d) <= '1'; else mask_e(d) <= '0'; end if;
        end loop;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- F/G：Hamming × D
  gen_ham : for d in 0 to D-1 generate
    ham : entity work.hamming24 port map (clk, v_e, cl_e, crs(d), hv(d), dist_g(d));
    costs_g(CW*d+CW-1 downto CW*d) <= std_logic_vector(dist_g(d)) when mask_g(d) = '1'
                                      else std_logic_vector(INVALID);
  end generate;

  process (clk)
  begin
    if rising_edge(clk) then
      mask_f <= mask_e;
      mask_g <= mask_f;
      int_sh(1) <= int_e and v_e;
      for i in 2 to TAG_LAT loop
        int_sh(i) <= int_sh(i-1);
      end loop;
    end if;
  end process;

  ---------------------------------------------------------------- WTA
  wta_i : entity work.wta generic map (D => D, CW => CW)
    port map (clk, hv(0), costs_g, w_valid, w_disp, w_min);

  ---------------------------------------------------------------- FIFO
  push <= w_valid and int_sh(TAG_LAT);
  pop  <= ov and out_ready and not border;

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
  border <= '1' when ox < 2 or ox + 3 > w_r or oy < 2 or oy + 3 > h_r else '0';
  ov     <= '1' when out_on = '1' and (border = '1' or f_cnt > 0) else '0';

  out_valid <= ov;
  out_disp  <= (others => '0') when border = '1' else fifo(f_rd);

  process (clk)
  begin
    if rising_edge(clk) then
      done_i <= '0';
      if rst = '1' then
        out_on <= '0'; ox <= 0; oy <= 0;
      elsif start = '1' then
        out_on <= '1'; ox <= 0; oy <= 0;
      elsif ov = '1' and out_ready = '1' then
        if ox = w_r - 1 then
          ox <= 0;
          if oy = h_r - 1 then
            out_on <= '0';
            done_i <= '1';
          else
            oy <= oy + 1;
          end if;
        else
          ox <= ox + 1;
        end if;
      end if;
    end if;
  end process;

  done <= done_i;
  busy <= running;
end architecture;
