-- hamming24 單元測試：讀 vectors/hamming.txt（a、b、期待距離），每 clk 送一筆，輸出端依序比對
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.all;

entity tb_hamming is
  generic (VEC_FILE : string := "vectors/hamming.txt");
end entity;

architecture sim of tb_hamming is
  constant T : time := 10 ns;
  signal clk       : std_logic := '0';
  signal in_valid  : std_logic := '0';
  signal a, b      : std_logic_vector(23 downto 0) := (others => '0');
  signal out_valid : std_logic;
  signal dist      : unsigned(4 downto 0);

  type int_mem is array (0 to 8191) of integer;
  signal exp_mem  : int_mem;
  signal n_sent   : integer := 0;
  signal sent_all : boolean := false;
begin
  clk <= not clk after T / 2;

  dut : entity work.hamming24
    port map (clk, in_valid, a, b, out_valid, dist);

  drive : process
    file f     : text open read_mode is VEC_FILE;
    variable l : line;
    variable va, vb, ve : integer;
    variable i : integer := 0;
  begin
    wait until rising_edge(clk);
    while not endfile(f) loop
      readline(f, l);
      read(l, va); read(l, vb); read(l, ve);
      a <= std_logic_vector(to_unsigned(va, 24));
      b <= std_logic_vector(to_unsigned(vb, 24));
      exp_mem(i) <= ve;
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
        if to_integer(dist) /= exp_mem(j) then
          errs := errs + 1;
          if errs <= 5 then
            report "MISMATCH #" & integer'image(j) & " got " & integer'image(to_integer(dist))
                   & " exp " & integer'image(exp_mem(j)) severity error;
          end if;
        end if;
        j := j + 1;
      end if;
      exit when sent_all and j = n_sent;
    end loop;
    if errs = 0 then
      report "tb_hamming PASS: " & integer'image(j) & " / " & integer'image(j);
    else
      report "tb_hamming FAIL: " & integer'image(errs) & " errors in " & integer'image(j) severity error;
    end if;
    finish;
  end process;
end architecture;
