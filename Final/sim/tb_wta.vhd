-- wta 單元測試：讀 vectors/wta_d<D>.txt（D 個 cost + 期待視差 + 期待 min2），每 clk 送一筆，輸出端依序比對
--   cost 寬度 CW = 5（有效 0 .. 24，無效 31）
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.all;

entity tb_wta is
  generic (
    D        : positive := 16;
    VEC_FILE : string   := "vectors/wta_d16.txt"
  );
end entity;

architecture sim of tb_wta is
  constant T  : time := 10 ns;
  constant CW : positive := 5;
  signal clk       : std_logic := '0';
  signal in_valid  : std_logic := '0';
  signal costs     : std_logic_vector(D*CW-1 downto 0) := (others => '0');
  signal out_valid : std_logic;
  signal disp      : unsigned(7 downto 0);   -- 與 stereo_core 輸出同寬，最大 D = 256
  signal min_cost  : unsigned(CW-1 downto 0);
  signal min2      : unsigned(CW-1 downto 0);

  type int_mem is array (0 to 8191) of integer;
  signal exp_mem  : int_mem;
  signal exp_m2   : int_mem;
  signal n_sent   : integer := 0;
  signal sent_all : boolean := false;

  function log2c(n : positive) return natural is
    variable r : natural := 0;
  begin
    while 2**r < n loop r := r + 1; end loop;
    return r;
  end function;
  constant LOGD : natural := log2c(D);
  signal disp_dut : unsigned(LOGD-1 downto 0);
begin
  clk <= not clk after T / 2;

  dut : entity work.wta
    generic map (D => D, CW => CW)
    port map (clk, in_valid, costs, out_valid, disp_dut, min_cost, min2);
  disp <= resize(disp_dut, 8);

  drive : process
    file f     : text open read_mode is VEC_FILE;
    variable l : line;
    variable v : integer;
    variable i : integer := 0;
  begin
    wait until rising_edge(clk);
    while not endfile(f) loop
      readline(f, l);
      for k in 0 to D-1 loop
        read(l, v);
        costs(CW*k+CW-1 downto CW*k) <= std_logic_vector(to_unsigned(v, CW));
      end loop;
      read(l, v);
      exp_mem(i) <= v;
      read(l, v);
      exp_m2(i) <= v;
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
        if to_integer(disp) /= exp_mem(j) or to_integer(min2) /= exp_m2(j) then
          errs := errs + 1;
          if errs <= 5 then
            report "MISMATCH #" & integer'image(j) & " got " & integer'image(to_integer(disp))
                   & " / " & integer'image(to_integer(min2))
                   & " exp " & integer'image(exp_mem(j)) & " / " & integer'image(exp_m2(j)) severity error;
          end if;
        end if;
        j := j + 1;
      end if;
      exit when sent_all and j = n_sent;
    end loop;
    if errs = 0 then
      report "tb_wta D=" & integer'image(D) & " PASS: " & integer'image(j) & " / " & integer'image(j);
    else
      report "tb_wta D=" & integer'image(D) & " FAIL: " & integer'image(errs) & " errors in " & integer'image(j) severity error;
    end if;
    finish;
  end process;
end architecture;
