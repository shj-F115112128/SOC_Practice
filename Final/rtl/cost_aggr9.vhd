-- 9x9 聚合（cost aggregation）：D 個 cost（即 Hamming distance）各自在 9x9 範圍加總，定義見 model/stereo_golden.py 的 aggregate()
--
--   輸入依 raster 順序，每個位置一組 D 個 5-bit cost（in_valid 為 1 的 clk 收一個位置，可不連續）
--   int_in = 0（census 無效的邊界位置）時該位置的 cost 視為 0
--   輸出：收到位置 m 的 cost 時，送出中心在 m - 4W - 4（上 4 列、左 4 行）的聚合結果 A（D 個 12-bit，最大 81 x 31 = 2511）
--         與該中心的 int_out；只有 int_out = 1 的結果有意義
--
--   直向：RAM 每個位址（行 x）存前 8 列 {C(y-1) … C(y-8)} 與各列的 int；
--         V(x) = C(y) + C(y-1) + … + C(y-8)，寫回 {C(y), C(y-1) … C(y-7)}（整行下移一列）
--   橫向：累加器 A(x) = A(x-1) + V(x) - V(x-9)，V(x-9) 取自 9 級移位暫存器（SRL）
--         每個位置只做一次減法、一次加法，與視窗寬度無關；RAM、移位暫存器、累加器的初值都是 0，
--         之後只在 valid 時同步更新，因此 A 恆等於最近 9 個 V 的和，不需要 reset
--   中心在內部的 9x9 範圍最多超出左右各 2 像素，落在相鄰列四周 2 像素的邊界上（cost = 0），不會混入其他列；
--   上方超出的 2 列是前一張影像結束時推進的空列（cost = 0），不會混入前一張影像
--
--   延遲 6 clk：t 讀 RAM → t+1 RAM 輸出暫存、遮罩 cost → t+2 直向每 3 列加總、寫回 RAM → t+3 直向和
--               → t+4 V(x) - V(x-9) → t+5 累加
--     RAM 讀出（約 2.4 ns）與加法分在不同級；RAM 輸出暫存器可用 BRAM 內建的
--   同一位址的讀、寫相隔 2 clk，下一次讀同一位址要等一整列，W >= 3 即無衝突
--   扇出大的控制訊號每 GS 個視差複製一份（dont_touch 避免合成時合併）
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity cost_aggr9 is
  generic (
    D     : positive := 128;
    MAX_W : positive := 512      -- 最大寬度（RAM 深度）
  );
  port (
    clk       : in  std_logic;
    in_valid  : in  std_logic;
    x         : in  natural range 0 to MAX_W-1;       -- 位置 m 的行
    int_in    : in  std_logic;
    costs_in  : in  std_logic_vector(D*5-1 downto 0); -- cost k 位於 (5k+4 downto 5k)
    out_valid : out std_logic;
    int_out   : out std_logic;
    costs_out : out std_logic_vector(D*12-1 downto 0) -- 聚合 cost k 位於 (12k+11 downto 12k)
  );
end entity;

architecture rtl of cost_aggr9 is
  constant RW : positive := D*5 + 1;                   -- 一列：D 個 cost + int
  constant NR : positive := 8;                         -- RAM 存的列數
  type ram_t is array (0 to MAX_W-1) of std_logic_vector(NR*RW-1 downto 0);
  signal ram : ram_t := (others => (others => '0'));

  -- 控制訊號分組：視差 k 使用第 k / GS 份
  constant GS : positive := 8;
  constant NG : positive := (D + GS - 1) / GS;
  attribute dont_touch : string;
  attribute max_fanout : integer;

  -- t+1：本位置的 cost 與 RAM 讀出值
  signal c1     : std_logic_vector(D*5-1 downto 0) := (others => '0');
  signal i1     : std_logic_vector(0 to NG-1) := (others => '0');   -- int_in
  signal rd     : std_logic_vector(NR*RW-1 downto 0) := (others => '0');
  signal x1     : natural range 0 to MAX_W-1 := 0;
  signal v1     : std_logic := '0';
  attribute dont_touch of i1 : signal is "true";

  -- t+2：已遮罩的 cost（最高位元 = int）與 RAM 輸出暫存器
  signal c2     : std_logic_vector(RW-1 downto 0) := (others => '0');
  signal rd2    : std_logic_vector(NR*RW-1 downto 0) := (others => '0');
  signal x2     : natural range 0 to MAX_W-1 := 0;
  signal v2     : std_logic := '0';
  attribute max_fanout of x2 : signal is 20;
  attribute max_fanout of v2 : signal is 40;

  -- t+3：直向每 3 列的和（最大 93）
  type p_arr is array (0 to D-1) of unsigned(6 downto 0);
  signal p0, p1, p2 : p_arr := (others => (others => '0'));
  signal pint   : std_logic := '0';
  signal v3     : std_logic := '0';

  -- t+4：直向和（最大 279）
  type v_arr is array (0 to D-1) of unsigned(8 downto 0);
  signal vsum   : v_arr := (others => (others => '0'));
  signal vint   : std_logic := '0';
  signal v4     : std_logic_vector(0 to NG-1) := (others => '0');
  attribute dont_touch of v4 : signal is "true";

  -- t+5：前 9 個直向和（dl(0) = V(x-1)、dl(8) = V(x-9)）與差值
  type dl_t is array (0 to 8) of v_arr;
  signal dl     : dl_t := (others => (others => (others => '0')));
  type df_arr is array (0 to D-1) of signed(9 downto 0);
  signal df     : df_arr := (others => (others => '0'));
  signal shint  : std_logic_vector(0 to 4) := (others => '0');
  signal v5     : std_logic_vector(0 to NG-1) := (others => '0');
  attribute dont_touch of v5 : signal is "true";

  -- t+6：累加器（輸出）
  type a_arr is array (0 to D-1) of unsigned(11 downto 0);
  signal acc    : a_arr := (others => (others => '0'));
  signal i_out  : std_logic := '0';
  signal v6     : std_logic := '0';

  -- 第 r 列（0 = y-1 … 7 = y-8）中 cost k 的值，擴充為 7 bit
  function row_cost(w : std_logic_vector; r, k : natural) return unsigned is
  begin
    return resize(unsigned(w(r*RW + 5*k + 4 downto r*RW + 5*k)), 7);
  end function;
begin
  -- t：讀 RAM
  process (clk)
  begin
    if rising_edge(clk) then
      v1 <= in_valid;
      c1 <= costs_in;
      i1 <= (others => int_in);
      x1 <= x;
      if in_valid = '1' then
        rd <= ram(x);
      end if;
    end if;
  end process;

  -- t+1：遮罩 cost、RAM 輸出暫存
  process (clk)
  begin
    if rising_edge(clk) then
      v2  <= v1;
      x2  <= x1;
      rd2 <= rd;
      c2(RW-1) <= i1(0);
      for k in 0 to D-1 loop
        if i1(k / GS) = '1' then
          c2(5*k+4 downto 5*k) <= c1(5*k+4 downto 5*k);
        else
          c2(5*k+4 downto 5*k) <= (others => '0');
        end if;
      end loop;
    end if;
  end process;

  -- t+2：直向每 3 列加總；整行下移一列寫回
  process (clk)
  begin
    if rising_edge(clk) then
      v3 <= v2;
      if v2 = '1' then
        ram(x2) <= rd2((NR-1)*RW-1 downto 0) & c2;
      end if;
      for k in 0 to D-1 loop
        p0(k) <= row_cost(c2, 0, k)  + row_cost(rd2, 0, k) + row_cost(rd2, 1, k);
        p1(k) <= row_cost(rd2, 2, k) + row_cost(rd2, 3, k) + row_cost(rd2, 4, k);
        p2(k) <= row_cost(rd2, 5, k) + row_cost(rd2, 6, k) + row_cost(rd2, 7, k);
      end loop;
      pint <= rd2(4*RW-1);               -- 第 y-4 列（直向中心）的 int
    end if;
  end process;

  -- t+3：直向和
  process (clk)
  begin
    if rising_edge(clk) then
      v4 <= (others => v3);
      for k in 0 to D-1 loop
        vsum(k) <= resize(p0(k), 9) + resize(p1(k), 9) + resize(p2(k), 9);
      end loop;
      vint <= pint;
    end if;
  end process;

  -- t+4：進入視窗的一行減去離開視窗的一行
  process (clk)
  begin
    if rising_edge(clk) then
      v5 <= v4;
      for k in 0 to D-1 loop
        df(k) <= signed('0' & vsum(k)) - signed('0' & dl(8)(k));
        if v4(k / GS) = '1' then
          dl(0)(k) <= vsum(k);
          for i in 1 to 8 loop
            dl(i)(k) <= dl(i-1)(k);
          end loop;
        end if;
      end loop;
      if v4(0) = '1' then
        shint <= vint & shint(0 to 3);
      end if;
    end if;
  end process;

  -- t+5：累加，中心為 x-4
  process (clk)
  begin
    if rising_edge(clk) then
      v6 <= v5(0);
      for k in 0 to D-1 loop
        if v5(k / GS) = '1' then
          acc(k) <= unsigned(signed(acc(k)) + resize(df(k), 12));
        end if;
      end loop;
      i_out <= shint(4);
    end if;
  end process;

  out_valid <= v6;
  int_out   <= i_out;
  gen_o : for k in 0 to D-1 generate
    costs_out(12*k+11 downto 12*k) <= std_logic_vector(acc(k));
  end generate;
end architecture;
