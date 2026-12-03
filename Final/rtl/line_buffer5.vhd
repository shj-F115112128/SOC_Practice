-- 5 列 line buffer：輸入目前列的像素，輸出同一行（x）由上到下 5 個像素
--   col：像素 r 位於 col(8r+7 downto 8r)，r = 0 為第 y-4 列（最舊），r = 4 為第 y 列（目前輸入）
--   內部 4 條 BRAM（各 MAX_W 個 8-bit），lb0 存第 y-1 列 … lb3 存第 y-4 列
--   時序：第 t clk 讀 lbk(x)，第 t+1 clk 輸出 col 並把整行往下移一列寫回（lb0 ← 新像素，lbk ← lb(k-1)）
--   同一位址的讀、寫相隔 1 clk，下一次讀同一位址要等一整列，所以 W >= 2 即無讀寫衝突
--   延遲 1 clk；各列 BRAM 放在各自的 generate 區塊，每個 RAM 只有一個 process 驅動
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity line_buffer5 is
  generic (MAX_W : positive := 512);
  port (
    clk       : in  std_logic;
    in_valid  : in  std_logic;
    x         : in  natural range 0 to MAX_W-1;
    pix       : in  std_logic_vector(7 downto 0);
    out_valid : out std_logic;
    col       : out std_logic_vector(5*8-1 downto 0)
  );
end entity;

architecture rtl of line_buffer5 is
  type rd_arr is array (0 to 3) of std_logic_vector(7 downto 0);
  signal rd    : rd_arr;                       -- lbk(x) 的讀出值
  signal pix_d : std_logic_vector(7 downto 0);
  signal x_d   : natural range 0 to MAX_W-1 := 0;
  signal v_d   : std_logic := '0';
begin
  process (clk)
  begin
    if rising_edge(clk) then
      v_d <= in_valid;
      if in_valid = '1' then
        pix_d <= pix;
        x_d   <= x;
      end if;
    end if;
  end process;

  gen_lb : for k in 0 to 3 generate
    type ram_t is array (0 to MAX_W-1) of std_logic_vector(7 downto 0);
    signal ram : ram_t := (others => (others => '0'));
    signal wdata : std_logic_vector(7 downto 0);
  begin
    -- 寫入資料：lb0 ← 新像素，lbk ← lb(k-1) 的舊值（整行下移一列）
    wdata <= pix_d when k = 0 else rd(k-1);

    process (clk)
    begin
      if rising_edge(clk) then
        if v_d = '1' then
          ram(x_d) <= wdata;
        end if;
        if in_valid = '1' then
          rd(k) <= ram(x);
        end if;
      end if;
    end process;
  end generate;

  out_valid <= v_d;
  col <= pix_d & rd(0) & rd(1) & rd(2) & rd(3);   -- r = 4 .. 0
end architecture;
