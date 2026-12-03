-- census5x5 單元測試：讀 vectors/census.txt（25 個像素 + 期待的 census），每 clk 送一筆，輸出端依序比對
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.all;

entity tb_census is
  generic (VEC_FILE : string := "vectors/census.txt");
end entity;

architecture sim of tb_census is
  constant T : time := 10 ns;
  signal clk       : std_logic := '0';
  signal in_valid  : std_logic := '0';
  signal win       : std_logic_vector(25*8-1 downto 0) := (others => '0');
  signal out_valid : std_logic;
  signal census_o  : std_logic_vector(23 downto 0);

  type int_mem is array (0 to 8191) of integer;
  signal exp_mem  : int_mem;
  signal n_sent   : integer := 0;
  signal sent_all : boolean := false;
begin
  clk <= not clk after T / 2;

  dut : entity work.census5x5
    port map (clk, in_valid, win, out_valid, census_o);

  drive : process
    file f     : text open read_mode is VEC_FILE;
    variable l : line;
    variable v : integer;
    variable i : integer := 0;
  begin
    wait until rising_edge(clk);
    while not endfile(f) loop
      readline(f, l);
      for k in 0 to 24 loop
        read(l, v);
        win(k*8+7 downto k*8) <= std_logic_vector(to_unsigned(v, 8));
      end loop;
      read(l, v);
      exp_mem(i) <= v;
      in_valid   <= '1';
      i := i + 1;
      n_sent <= i;
      wait until rising_edge(clk);
    end loop;
    in_valid <= '0';
    sent_all <= true;
    wait;
  end process;

  check : process
    variable j, errs : integer := 0;
  begin
    loop
      wait until rising_edge(clk);
      if out_valid = '1' then
        if to_integer(unsigned(census_o)) /= exp_mem(j) then
          errs := errs + 1;
          if errs <= 5 then
            report "MISMATCH #" & integer'image(j) & " got " & integer'image(to_integer(unsigned(census_o)))
                   & " exp " & integer'image(exp_mem(j)) severity error;
          end if;
        end if;
        j := j + 1;
      end if;
      exit when sent_all and j = n_sent;
    end loop;
    if errs = 0 then
      report "tb_census PASS: " & integer'image(j) & " / " & integer'image(j);
    else
      report "tb_census FAIL: " & integer'image(errs) & " errors in " & integer'image(j) severity error;
    end if;
    finish;
  end process;
end architecture;
