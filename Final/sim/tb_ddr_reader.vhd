-- ddr_reader + 2 顆 pingpong_buf + AXI 記憶體模型
--   記憶體內容 mem(i) = i；通道 0 從 BASE0、通道 1 從 BASE1 各讀 N 個 word
--   消耗端模擬運算核心：每 8 clk 同時從兩顆 PingPong 各取 1 個 word（1 word = 8 像素，核心每 clk 用 1 像素），
--   兩顆都有資料才取；輪到該取卻取不到時，每多等 1 clk 記 1 clk 等待
--   檢查：資料順序、burst 數 = 2 × ceil(N / BANK)、rd_done 出現
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_ddr_reader is
  generic (
    BANK    : positive := 32;
    N       : positive := 1000;
    GAP_PCT : natural  := 0
  );
end entity;

architecture sim of tb_ddr_reader is
  constant T     : time := 6.667 ns;           -- 150 MHz
  constant BASE0 : natural := 16#01000#;
  constant BASE1 : natural := 16#20000#;

  signal clk   : std_logic := '0';
  signal rst   : std_logic := '1';
  signal start : std_logic := '0';
  signal rd_done : std_logic;

  signal pp_free, pp_valid : std_logic_vector(1 downto 0);
  signal pp_last  : std_logic;
  signal pp_data  : std_logic_vector(63 downto 0);
  signal n_bursts : unsigned(31 downto 0);

  signal araddr : std_logic_vector(31 downto 0);
  signal arlen  : std_logic_vector(7 downto 0);
  signal arsize : std_logic_vector(2 downto 0);
  signal arburst: std_logic_vector(1 downto 0);
  signal arvalid, arready, rlast, rvalid, rready : std_logic;
  signal rdata  : std_logic_vector(63 downto 0);
  signal rresp  : std_logic_vector(1 downto 0);

  type d_arr is array (0 to 1) of std_logic_vector(63 downto 0);
  signal q_valid, q_ready : std_logic_vector(1 downto 0) := "00";
  signal q_data : d_arr;
  signal clear  : std_logic := '0';
  signal done_seen : boolean := false;
begin
  clk <= not clk after T / 2;

  dut : entity work.ddr_reader
    generic map (BANK => BANK)
    port map (clk, rst, start, to_unsigned(BASE0, 32), to_unsigned(BASE1, 32), to_unsigned(N, 20), to_unsigned(N, 20), rd_done,
              pp_free, pp_valid, pp_last, pp_data, n_bursts,
              araddr, arlen, arsize, arburst, arvalid, arready, rdata, rresp, rlast, rvalid, rready);

  gen_pp : for c in 0 to 1 generate
    pp : entity work.pingpong_buf
      generic map (BANK => BANK, WIDTH => 64)
      port map (clk, clear, pp_free(c), pp_valid(c), pp_data, pp_last, q_valid(c), q_data(c), q_ready(c), open);
  end generate;

  mem : entity work.axi_mem_bfm
    generic map (WORDS => 2**17, RD_LAT => 24, GAP_PCT => GAP_PCT)
    port map (clk => clk, s_araddr => araddr, s_arlen => arlen, s_arvalid => arvalid, s_arready => arready,
              s_rdata => rdata, s_rresp => rresp, s_rlast => rlast, s_rvalid => rvalid, s_rready => rready);

  process (clk)
  begin
    if rising_edge(clk) then
      if rd_done = '1' then done_seen <= true; end if;
    end if;
  end process;

  consumer : process
    variable k, errs, waits, t0, t1 : natural := 0;
    variable tick : natural := 0;
    variable exp_bursts : natural;
  begin
    wait for 10 * T; wait until rising_edge(clk);
    rst <= '0'; clear <= '1';
    wait until rising_edge(clk);
    clear <= '0'; start <= '1';
    wait until rising_edge(clk);
    start <= '0';
    -- 第一個 word 之前的時間（每幀開頭的填充）不算等待
    loop
      wait until rising_edge(clk);
      tick := tick + 1;
      exit when q_valid = "11";
    end loop;
    t0 := tick;
    while k < N loop
      if q_valid = "11" then
        if to_integer(unsigned(q_data(0))) /= BASE0 / 8 + k or to_integer(unsigned(q_data(1))) /= BASE1 / 8 + k then
          errs := errs + 1;
          if errs <= 5 then report "MISMATCH word " & integer'image(k) severity error; end if;
        end if;
        q_ready <= "11";
        wait until rising_edge(clk); tick := tick + 1;
        q_ready <= "00";
        k := k + 1;
        if k < N then
          for i in 1 to 7 loop                   -- 核心用完這 8 個像素
            wait until rising_edge(clk); tick := tick + 1;
          end loop;
        end if;
      else
        waits := waits + 1;                      -- 該取卻取不到
        wait until rising_edge(clk); tick := tick + 1;
      end if;
    end loop;
    t1 := tick;
    for i in 1 to 20 loop wait until rising_edge(clk); end loop;

    exp_bursts := 2 * ((N + BANK - 1) / BANK);
    if to_integer(n_bursts) /= exp_bursts then
      errs := errs + 1;
      report "burst count " & integer'image(to_integer(n_bursts)) & " exp " & integer'image(exp_bursts) severity error;
    end if;
    if not done_seen then
      errs := errs + 1;
      report "rd_done not seen" severity error;
    end if;
    report "BANK=" & integer'image(BANK) & " GAP=" & integer'image(GAP_PCT) & "%: " & integer'image(N) & " words x 2, "
           & integer'image(to_integer(n_bursts)) & " bursts, first word at clk " & integer'image(t0)
           & ", wait " & integer'image(waits) & " clk over " & integer'image(t1 - t0) & " clk";
    if errs = 0 then report "tb_ddr_reader PASS"; else report "tb_ddr_reader FAIL: " & integer'image(errs) severity error; end if;
    finish;
  end process;
end architecture;
