-- 24-bit Hamming 距離：dist = popcount(a XOR b)，範圍 0 .. 24
--   兩級管線：第 1 級 XOR 後分成 4 組 6-bit 各自計數，第 2 級加總；延遲 2 clk
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity hamming24 is
  port (
    clk       : in  std_logic;
    in_valid  : in  std_logic;
    a         : in  std_logic_vector(23 downto 0);
    b         : in  std_logic_vector(23 downto 0);
    out_valid : out std_logic;
    dist      : out unsigned(4 downto 0)
  );
end entity;

architecture rtl of hamming24 is
  type cnt_arr is array (0 to 3) of unsigned(2 downto 0);
  signal part    : cnt_arr;
  signal valid_1 : std_logic := '0';
begin
  process (clk)
    variable x   : std_logic_vector(23 downto 0);
    variable cnt : unsigned(2 downto 0);
  begin
    if rising_edge(clk) then
      -- 第 1 級：6 bit 一組計數（每組 0 .. 6）
      x := a xor b;
      for g in 0 to 3 loop
        cnt := (others => '0');
        for i in 0 to 5 loop
          if x(g*6 + i) = '1' then
            cnt := cnt + 1;
          end if;
        end loop;
        part(g) <= cnt;
      end loop;
      valid_1 <= in_valid;

      -- 第 2 級：加總
      dist <= resize(part(0), 5) + resize(part(1), 5) + resize(part(2), 5) + resize(part(3), 5);
      out_valid <= valid_1;
    end if;
  end process;
end architecture;
