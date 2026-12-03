-- 5x5 Census 轉換
--   win：25 個 8-bit 像素，列優先排列，像素 k 位於 win(8k+7 downto 8k)，k = 0 為 (-2,-2)，k = 12 為中心
--   census_o：24 個鄰居（略過中心）依序對應 bit 23 .. bit 0，鄰居 < 中心 記 1
--   延遲 1 clk
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity census5x5 is
  port (
    clk       : in  std_logic;
    in_valid  : in  std_logic;
    win       : in  std_logic_vector(25*8-1 downto 0);
    out_valid : out std_logic;
    census_o  : out std_logic_vector(23 downto 0)
  );
end entity;

architecture rtl of census5x5 is
begin
  process (clk)
    variable c   : unsigned(7 downto 0);
    variable p   : unsigned(7 downto 0);
    variable bit_i : integer;
  begin
    if rising_edge(clk) then
      c := unsigned(win(12*8+7 downto 12*8));
      bit_i := 23;
      for k in 0 to 24 loop
        if k /= 12 then
          p := unsigned(win(k*8+7 downto k*8));
          if p < c then
            census_o(bit_i) <= '1';
          else
            census_o(bit_i) <= '0';
          end if;
          bit_i := bit_i - 1;
        end if;
      end loop;
      out_valid <= in_valid;
    end if;
  end process;
end architecture;
