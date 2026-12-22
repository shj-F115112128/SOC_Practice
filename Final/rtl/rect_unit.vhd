-- rect_unit：影像校正（rectification），依查表做雙線性內插，每 clk 輸出 1 個像素
--
--   輸入（皆為 FWFT，64 bit word）：
--     raw  未校正灰階影像，raster 順序，1 word = 8 個像素（寬度須為 8 的倍數，每列剛好 W/8 個 word）
--     map  校正查表，每一輸出列 = 1 個列標頭 word + W/2 個像素 word（低 32 bit 為偶數 x、高 32 bit 為奇數 x）
--          列標頭：bit 10:0 = YMIN（之後各列還會用到的最小原圖列），bit 26:16 = NEED（本列需要已載入的原圖列數）
--          像素  ：bit 10:0 = x0、21:11 = y0、25:22 = fx、29:26 = fy（x、y 小數 × 16）、31 = 影像外（輸出 0）
--          I = [(a(16 − fx) + b·fx)(16 − fy) + (c(16 − fx) + d·fx)fy + 128] / 256，
--          a、b、c、d 為原圖 (x0, y0)、(x0 + 1, y0)、(x0, y0 + 1)、(x0 + 1, y0 + 1)（與 ARM 軟體 to_gray 相同）
--   輸出：校正後影像（mirror = 1 時每列左右翻轉），1 word = 8 個像素，寫進輸出 PingPong（需 out_free）
--
--   原圖列快取：K 列環形緩衝，第 y 列放在 slot y mod K。依 (列奇偶, 行奇偶) 分成 4 個 bank，
--     雙線性的 4 個鄰點一定落在 4 個不同 bank，同一 clk 讀齊；bank 每個 entry 32 bit = 同一列 4 個同奇偶的像素，
--     載入時 1 個 raw word 剛好寫偶數 bank、奇數 bank 各 1 個 entry
--   載入條件：第 r 列會蓋掉第 r − K 列，只有 r − K < YMIN（延遲 8 clk，等管線中前一列的讀取結束）才載入
--   計算條件：已載入列數 >= NEED，且該列的輸出列緩衝（2 列輪流）是空的
--   YMIN 須非遞減、NEED − YMIN <= K（ARM 端產生查表時檢查），否則會停住
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity rect_unit is
  generic (
    RW : positive := 640;      -- 最大寬度（8 的倍數）
    K  : positive := 64        -- 原圖列快取的列數（偶數）
  );
  port (
    clk       : in  std_logic;
    rst       : in  std_logic;
    start     : in  std_logic;                       -- 1 clk，同時清除上游 PingPong
    width     : in  unsigned(10 downto 0);
    height    : in  unsigned(10 downto 0);
    mirror    : in  std_logic;
    -- 未校正影像（FWFT）
    raw_valid : in  std_logic;
    raw_data  : in  std_logic_vector(63 downto 0);
    raw_pop   : out std_logic;
    -- 查表（FWFT）
    map_valid : in  std_logic;
    map_data  : in  std_logic_vector(63 downto 0);
    map_pop   : out std_logic;
    -- 輸出 PingPong 寫入端
    out_free  : in  std_logic;
    out_valid : out std_logic;
    out_data  : out std_logic_vector(63 downto 0);
    out_last  : out std_logic
  );
end entity;

architecture rtl of rect_unit is
  constant CW : positive := RW / 8;          -- 一列最多幾個 word
  function pow2(n : positive) return positive is
    variable p : positive := 1;
  begin
    while p < n loop p := 2 * p; end loop;
    return p;
  end function;
  constant CWP : positive := pow2(CW);       -- 位址步距取 2 的次方，位址只需接線、不需乘法
  constant KH : positive := K / 2;           -- 每個 bank 存幾列
  constant BD : positive := KH * CWP;         -- bank 深度（entry）

  type bank_t is array (0 to BD - 1) of std_logic_vector(31 downto 0);
  type addr4_t is array (0 to 3) of natural range 0 to BD - 1;
  type data4_t is array (0 to 3) of std_logic_vector(31 downto 0);
  type sel2_t  is array (0 to 1) of natural range 0 to 3;

  -- 影像參數（start 時鎖定）
  signal w_m1, h_m1 : natural range 0 to 2047 := 0;
  signal wwords_m1  : natural range 0 to CW - 1 := 0;
  signal mir        : std_logic := '0';

  -- 載入端
  signal ld_row  : natural range 0 to 2047 := 0;   -- 已載入的列數（= 目前載入中的列）
  signal ld_col  : natural range 0 to CW - 1 := 0;
  signal ld_end  : std_logic := '1';               -- 全部載完
  signal ld_go   : std_logic;
  signal wa      : natural range 0 to BD - 1;
  signal even_w, odd_w : std_logic_vector(31 downto 0);
  type ys_t is array (0 to 7) of natural range 0 to 2047;
  signal ys      : ys_t := (others => 0);          -- YMIN 延遲線
  signal cur_ymin : natural range 0 to 2047 := 0;

  -- 計算端
  type cst_t is (C_IDLE, C_HDR, C_WAIT, C_RUN);
  signal cst     : cst_t := C_IDLE;
  signal c_x     : natural range 0 to 2047 := 0;
  signal c_y     : natural range 0 to 2047 := 0;
  signal half    : std_logic := '0';
  signal need    : natural range 0 to 2047 := 0;
  signal ob_w    : natural range 0 to 1 := 0;      -- 目前列寫哪一個輸出列緩衝
  signal issue   : std_logic;
  signal ent     : std_logic_vector(31 downto 0);

  -- 輸出列緩衝狀態：busy = 計算中或待寫出，full = 整列已寫完
  signal ob_busy, ob_full : std_logic_vector(1 downto 0) := "00";
  signal seal    : std_logic;                      -- 管線最後一級寫入某列最後一個像素
  signal seal_b  : natural range 0 to 1;

  -- 管線
  signal s1_v, s2_v, s3_v, s4_v, s5_v, s6_v, s7_v, s8_v, s9_v : std_logic := '0';
  signal s1_rh0, s1_rh1 : natural range 0 to KH - 1 := 0;
  signal s1_ch0, s1_ch1 : natural range 0 to RW / 2 := 0;
  type meta_t is record
    p, q   : std_logic;
    fx, fy : unsigned(3 downto 0);
    inv    : std_logic;
    xo     : natural range 0 to 2047;
    ob     : natural range 0 to 1;
    eol    : std_logic;
  end record;
  constant META0 : meta_t := ('0', '0', (others => '0'), (others => '0'), '0', 0, 0, '0');
  signal m1, m2, m3, m4, m5, m6, m7, m8, m9 : meta_t := META0;
  signal qa, qb, qc, qd : unsigned(11 downto 0) := (others => '0');
  signal pt, pbt : unsigned(16 downto 0) := (others => '0');
  signal s2_addr : addr4_t := (others => 0);
  signal s2_bs, s3_bs, s4_bs : sel2_t := (others => 0);   -- 偶數行 / 奇數行 bank 的 byte 位置
  signal dout, dreg : data4_t := (others => (others => '0'));
  signal pa, pb, pc, pd : unsigned(7 downto 0) := (others => '0');
  signal top, bot : unsigned(11 downto 0) := (others => '0');

  -- 輸出列緩衝（2 列 × CW word，8 個 byte lane 各自寫入）
  type lane_t is array (0 to 2 * CWP - 1) of std_logic_vector(7 downto 0);
  signal res     : std_logic_vector(7 downto 0) := (others => '0');
  signal ob_wa   : natural range 0 to 2 * CWP - 1;
  signal ob_lane : natural range 0 to 7;
  signal ob_we   : std_logic;

  -- 寫出端
  signal d_b     : natural range 0 to 1 := 0;
  signal d_col   : natural range 0 to CW - 1 := 0;
  signal d_row   : natural range 0 to 2047 := 0;
  signal d_go    : std_logic;
  signal d_word  : std_logic_vector(63 downto 0);

  function bsel(w : std_logic_vector(31 downto 0); i : natural) return unsigned is
  begin
    return unsigned(w(8*i+7 downto 8*i));
  end function;
begin
  assert RW mod 8 = 0 and K mod 2 = 0 report "rect_unit: RW must be a multiple of 8, K even" severity failure;

  ---------------------------------------------------------------- 載入端：raw word → 4 個 bank
  ld_go   <= '1' when ld_end = '0' and raw_valid = '1' and ld_row < ys(7) + K else '0';
  raw_pop <= ld_go;
  wa      <= ((ld_row / 2) mod KH) * CWP + ld_col;
  even_w  <= raw_data(55 downto 48) & raw_data(39 downto 32) & raw_data(23 downto 16) & raw_data(7 downto 0);
  odd_w   <= raw_data(63 downto 56) & raw_data(47 downto 40) & raw_data(31 downto 24) & raw_data(15 downto 8);

  -- 4 個 bank：b = 列奇偶 × 2 + 行奇偶；一個寫入埠（載入端）、一個讀出埠（管線 S2 → S3）
  banks : for b in 0 to 3 generate
    signal ram : bank_t;
  begin
    process (clk)
    begin
      if rising_edge(clk) then
        if ld_go = '1' and (ld_row mod 2) = b / 2 then
          if b mod 2 = 0 then ram(wa) <= even_w; else ram(wa) <= odd_w; end if;
        end if;
        dout(b) <= ram(s2_addr(b));
      end if;
    end process;
  end generate;

  process (clk)
  begin
    if rising_edge(clk) then
      ys(0) <= cur_ymin;
      for i in 1 to 7 loop ys(i) <= ys(i - 1); end loop;
      if rst = '1' then
        ld_end <= '1';
      elsif start = '1' then
        ld_row <= 0; ld_col <= 0; ld_end <= '0';
        ys <= (others => 0);
      elsif ld_go = '1' then
        if ld_col = wwords_m1 then
          ld_col <= 0;
          ld_row <= ld_row + 1;
          if ld_row = h_m1 then ld_end <= '1'; end if;
        else
          ld_col <= ld_col + 1;
        end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- 計算端：讀列標頭、等原圖列、逐像素送進管線
  ent     <= map_data(63 downto 32) when half = '1' else map_data(31 downto 0);
  issue   <= '1' when cst = C_RUN and map_valid = '1' else '0';
  map_pop <= '1' when map_valid = '1' and (cst = C_HDR or (cst = C_RUN and half = '1')) else '0';

  process (clk)
    variable x0, y0 : natural range 0 to 2047;
    variable inv : std_logic;
  begin
    if rising_edge(clk) then
      s1_v <= '0';
      if rst = '1' then
        cst <= C_IDLE;
      elsif start = '1' then
        cst <= C_HDR;
        w_m1 <= to_integer(width) - 1;
        h_m1 <= to_integer(height) - 1;
        wwords_m1 <= to_integer(width) / 8 - 1;
        mir  <= mirror;
        c_y <= 0; ob_w <= 0; cur_ymin <= 0;
      else
        case cst is
          when C_IDLE => null;

          when C_HDR =>
            if map_valid = '1' then
              cur_ymin <= to_integer(unsigned(map_data(10 downto 0)));
              need     <= to_integer(unsigned(map_data(26 downto 16)));
              cst      <= C_WAIT;
            end if;

          when C_WAIT =>
            if ld_row >= need and ob_busy(ob_w) = '0' then
              c_x  <= 0;
              half <= '0';
              cst  <= C_RUN;
            end if;

          when C_RUN =>
            if map_valid = '1' then
              -- 像素進管線 S1
              inv := ent(31);
              if inv = '1' then
                x0 := 0; y0 := 0;
              else
                x0 := to_integer(unsigned(ent(10 downto 0)));
                y0 := to_integer(unsigned(ent(21 downto 11)));
              end if;
              s1_v   <= '1';
              s1_rh0 <= (y0 / 2 + y0 mod 2) mod KH;      -- 偶數列 bank 的列：y0 偶數取 y0，奇數取 y0 + 1
              s1_rh1 <= (y0 / 2) mod KH;                 -- 奇數列 bank 的列：y0 奇數取 y0，偶數取 y0 + 1
              s1_ch0 <= x0 / 2 + x0 mod 2;
              s1_ch1 <= x0 / 2;
              if y0 mod 2 = 1 then m1.p <= '1'; else m1.p <= '0'; end if;
              if x0 mod 2 = 1 then m1.q <= '1'; else m1.q <= '0'; end if;
              m1.fx  <= unsigned(ent(25 downto 22));
              m1.fy  <= unsigned(ent(29 downto 26));
              m1.inv <= inv;
              if mir = '1' then m1.xo <= w_m1 - c_x; else m1.xo <= c_x; end if;
              m1.ob  <= ob_w;
              if c_x = w_m1 then m1.eol <= '1'; else m1.eol <= '0'; end if;

              half <= not half;
              if c_x = w_m1 then
                ob_w <= 1 - ob_w;
                if c_y = h_m1 then
                  cst <= C_IDLE;
                else
                  c_y <= c_y + 1;
                  cst <= C_HDR;
                end if;
              else
                c_x <= c_x + 1;
              end if;
            end if;
        end case;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- 管線 S2 ~ S7（不停頓）
  process (clk)
    variable rh : natural range 0 to KH - 1;
    variable ch : natural range 0 to RW / 2;
    variable px : data4_t;
    variable a, b, c, d : unsigned(7 downto 0);
    type pix4_t is array (0 to 3) of unsigned(7 downto 0);
    variable pix : pix4_t;
    variable bi : natural range 0 to 3;
    function "xor"(l : natural; r : natural) return natural is
    begin
      return to_integer(to_unsigned(l, 2) xor to_unsigned(r, 2));
    end function;
  begin
    if rising_edge(clk) then
      -- S2：bank 位址
      s2_v <= s1_v; m2 <= m1;
      for b4 in 0 to 3 loop
        if b4 / 2 = 0 then rh := s1_rh0; else rh := s1_rh1; end if;
        if b4 mod 2 = 0 then ch := s1_ch0; else ch := s1_ch1; end if;
        s2_addr(b4) <= rh * CWP + (ch / 4) mod CWP;
      end loop;
      s2_bs(0) <= s1_ch0 mod 4;
      s2_bs(1) <= s1_ch1 mod 4;
      -- S3：BRAM 讀出（banks 中）；S4：輸出暫存
      s3_v <= s2_v; m3 <= m2; s3_bs <= s2_bs;
      s4_v <= s3_v; m4 <= m3; s4_bs <= s3_bs;
      dreg <= dout;
      -- S5：選 byte，依 (y0, x0) 的奇偶對應到 a、b、c、d
      s5_v <= s4_v; m5 <= m4;
      for b4 in 0 to 3 loop
        pix(b4) := bsel(dreg(b4), s4_bs(b4 mod 2));
      end loop;
      -- bank 編號 = 列奇偶 × 2 + 行奇偶；a = (p, q)、b = (p, not q)、c = (not p, q)、d = (not p, not q)
      bi := 0; if m4.p = '1' then bi := 2; end if; if m4.q = '1' then bi := bi + 1; end if;
      pa <= pix(bi);                  -- (y0, x0)
      pb <= pix(bi xor 1);            -- (y0, x0 + 1)：行奇偶相反
      pc <= pix(bi xor 2);            -- (y0 + 1, x0)：列奇偶相反
      pd <= pix(bi xor 3);            -- (y0 + 1, x0 + 1)
      -- S6：水平內插的四個乘積；S7：相加
      s6_v <= s5_v; m6 <= m5;
      qa <= resize(pa * (to_unsigned(16, 5) - m5.fx), 12);
      qb <= resize(pb * m5.fx, 12);
      qc <= resize(pc * (to_unsigned(16, 5) - m5.fx), 12);
      qd <= resize(pd * m5.fx, 12);
      s7_v <= s6_v; m7 <= m6;
      top <= qa + qb;
      bot <= qc + qd;
    end if;
  end process;

  -- S8：垂直內插的兩個乘積；S9：相加、四捨五入；之後一拍寫進輸出列緩衝
  process (clk)
    variable acc : unsigned(16 downto 0);
  begin
    if rising_edge(clk) then
      s8_v <= s7_v; m8 <= m7;
      pt  <= resize(top * (to_unsigned(16, 5) - m7.fy), 17);
      pbt <= resize(bot * m7.fy, 17);
      s9_v <= s8_v; m9 <= m8;
      acc := pt + pbt + 128;
      if m8.inv = '1' then
        res <= (others => '0');
      else
        res <= std_logic_vector(acc(15 downto 8));
      end if;
    end if;
  end process;
  ob_we   <= s9_v;
  ob_lane <= m9.xo mod 8;
  ob_wa   <= m9.ob * CWP + (m9.xo / 8) mod CWP;
  seal    <= s9_v and m9.eol;
  seal_b  <= m9.ob;

  lanes : for j in 0 to 7 generate
    signal ob_ram : lane_t;                     -- 每個 lane 一塊獨立的 LUTRAM
    attribute ram_style : string;
    attribute ram_style of ob_ram : signal is "distributed";
  begin
    process (clk)
    begin
      if rising_edge(clk) then
        if ob_we = '1' and ob_lane = j then
          ob_ram(ob_wa) <= res;
        end if;
      end if;
    end process;
    d_word(8*j+7 downto 8*j) <= ob_ram(d_b * CWP + d_col);
  end generate;

  ---------------------------------------------------------------- 寫出端：整列寫完的列緩衝 → 輸出 PingPong
  d_go      <= ob_full(d_b) and out_free;
  out_valid <= d_go;
  out_data  <= d_word;
  out_last  <= '1' when d_go = '1' and d_row = h_m1 and d_col = wwords_m1 else '0';

  process (clk)
  begin
    if rising_edge(clk) then
      if rst = '1' or start = '1' then
        ob_busy <= "00"; ob_full <= "00";
        d_b <= 0; d_col <= 0; d_row <= 0;
      else
        if cst = C_WAIT and ld_row >= need and ob_busy(ob_w) = '0' then
          ob_busy(ob_w) <= '1';
        end if;
        if seal = '1' then
          ob_full(seal_b) <= '1';
        end if;
        if d_go = '1' then
          if d_col = wwords_m1 then
            d_col <= 0;
            ob_full(d_b) <= '0';
            ob_busy(d_b) <= '0';
            d_b   <= 1 - d_b;
            d_row <= d_row + 1;
          else
            d_col <= d_col + 1;
          end if;
        end if;
      end if;
    end if;
  end process;
end architecture;
