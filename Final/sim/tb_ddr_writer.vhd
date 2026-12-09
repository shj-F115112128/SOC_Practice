-- 輸出 PingPong + ddr_writer + AXI 記憶體模型
--   產生端模擬 pack：每 PROD_PERIOD clk 產生 1 個 word（核心每 clk 1 個視差，8 個視差 = 1 word），
--     寫進 PingPong 前要等 wr_free；最後一個 word 帶 wr_last
--   連續跑兩張：第 1 張 NBYTES byte，第 2 張 37 byte（5 個 word，少於一個 bank，最後一個 word 只有 5 byte 有效）
--   檢查：
--     監看 AW / W：位址連續、burst 長度、WLAST 位置、WSTRB（最後一個 word 只寫有效 byte）、資料
--     寫完後經記憶體模型的讀取通道讀回整塊區域：有效 byte = 寫入值，無效 byte 保留原值（mem(i) = i）
--     burst 數 = ceil(word 數 / BANK)、wr_done 出現、wr_err = 0、記憶體模型的 wlast_err = 0
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_ddr_writer is
  generic (
    BANK        : positive := 32;
    NBYTES      : positive := 8005;     -- 第 1 張影像 byte 數（不是 8 的倍數，測 WSTRB）
    WGAP_PCT    : natural  := 0;
    PROD_PERIOD : positive := 8
  );
end entity;

architecture sim of tb_ddr_writer is
  constant T : time := 6.667 ns;           -- 150 MHz
  type int_arr is array (0 to 1) of natural;
  constant BASES  : int_arr := (16#02000#, 16#40000#);
  constant SIZES  : int_arr := (NBYTES, 37);

  signal clk   : std_logic := '0';
  signal rst   : std_logic := '1';
  signal clear : std_logic := '0';
  signal start : std_logic := '0';
  signal base  : unsigned(31 downto 0) := (others => '0');
  signal nb_s  : unsigned(22 downto 0) := (others => '0');   -- 不能叫 nbytes：VHDL 不分大小寫，會與 generic NBYTES 同名
  signal wr_done, wr_err : std_logic;
  signal n_bursts : unsigned(31 downto 0);

  -- PingPong 寫入端（產生端）與讀出端（ddr_writer）
  signal pp_wfree, pp_wv, pp_wl : std_logic := '0';
  signal pp_wd : std_logic_vector(63 downto 0) := (others => '0');
  signal src_valid, src_ready : std_logic;
  signal src_data : std_logic_vector(63 downto 0);

  -- AXI
  signal awaddr : std_logic_vector(31 downto 0);
  signal awlen  : std_logic_vector(7 downto 0);
  signal awsize : std_logic_vector(2 downto 0);
  signal awburst: std_logic_vector(1 downto 0);
  signal awvalid, awready, wlast, wvalid, wready, bvalid, bready : std_logic;
  signal wdata  : std_logic_vector(63 downto 0);
  signal wstrb  : std_logic_vector(7 downto 0);
  signal bresp  : std_logic_vector(1 downto 0);
  signal araddr : std_logic_vector(31 downto 0) := (others => '0');
  signal arlen  : std_logic_vector(7 downto 0) := (others => '0');
  signal arvalid : std_logic := '0';
  signal arready, rlast, rvalid : std_logic;
  signal rready : std_logic := '1';
  signal rdata  : std_logic_vector(63 downto 0);
  signal rresp  : std_logic_vector(1 downto 0);
  signal wlast_err : std_logic;

  -- 監看端用的目前影像資訊（由 ctrl 設定）
  signal cur_f     : natural := 0;
  signal mon_errs  : natural := 0;
  signal done_cnt  : natural := 0;

  function wordval(f, k : natural) return std_logic_vector is
  begin
    return std_logic_vector(to_unsigned(f + 1, 16)) & std_logic_vector(to_unsigned(k, 24))
         & std_logic_vector(to_unsigned((k * 37 + 11) mod 2**24, 24));
  end function;

  function nwords(nb : natural) return natural is
  begin
    return (nb + 7) / 8;
  end function;

  -- 最後一個 word 的 WSTRB
  function last_strb(nb : natural) return std_logic_vector is
    variable s : std_logic_vector(7 downto 0);
  begin
    for b in 0 to 7 loop
      if nb mod 8 = 0 or b < nb mod 8 then s(b) := '1'; else s(b) := '0'; end if;
    end loop;
    return s;
  end function;
begin
  clk <= not clk after T / 2;

  pp : entity work.pingpong_buf
    generic map (BANK => BANK, WIDTH => 64)
    port map (clk, clear, pp_wfree, pp_wv, pp_wd, pp_wl, src_valid, src_data, src_ready, open);

  dut : entity work.ddr_writer
    generic map (BANK => BANK)
    port map (clk, rst, start, base, nb_s, wr_done, wr_err, src_valid, src_data, src_ready, n_bursts,
              awaddr, awlen, awsize, awburst, awvalid, awready, wdata, wstrb, wlast, wvalid, wready,
              bresp, bvalid, bready);

  mem : entity work.axi_mem_bfm
    generic map (WORDS => 2**16, RD_LAT => 24, WR_LAT => 8, WGAP_PCT => WGAP_PCT)
    port map (clk => clk,
              s_araddr => araddr, s_arlen => arlen, s_arvalid => arvalid, s_arready => arready,
              s_rdata => rdata, s_rresp => rresp, s_rlast => rlast, s_rvalid => rvalid, s_rready => rready,
              s_awaddr => awaddr, s_awlen => awlen, s_awvalid => awvalid, s_awready => awready,
              s_wdata => wdata, s_wstrb => wstrb, s_wlast => wlast, s_wvalid => wvalid, s_wready => wready,
              s_bresp => bresp, s_bvalid => bvalid, s_bready => bready, wlast_err => wlast_err);

  -- 監看 AW / W（在 clk 上升緣取樣，與記憶體模型看到的相同）
  monitor : process
    variable f, widx, bidx, blen, bcnt, errs, nw : natural := 0;
    variable exp_strb : std_logic_vector(7 downto 0);
    variable last_f : integer := -1;
  begin
    wait until rising_edge(clk);
    f := cur_f;
    if f /= last_f then                    -- 新的一張影像
      widx := 0; bcnt := 0; last_f := f;
    end if;
    nw := nwords(SIZES(f));
    if awvalid = '1' and awready = '1' then
      if to_integer(unsigned(awaddr)) /= BASES(f) + 8 * widx then
        errs := errs + 1;
        report "AW addr " & integer'image(to_integer(unsigned(awaddr))) & " exp "
               & integer'image(BASES(f) + 8 * widx) severity error;
      end if;
      blen := nw - widx;
      if blen > BANK then blen := BANK; end if;
      if to_integer(unsigned(awlen)) /= blen - 1 or awsize /= "011" or awburst /= "01" then
        errs := errs + 1;
        report "AW len/size/burst wrong at word " & integer'image(widx) severity error;
      end if;
      bidx := 0;
      bcnt := bcnt + 1;
    end if;
    if wvalid = '1' and wready = '1' then
      if widx = nw - 1 then exp_strb := last_strb(SIZES(f)); else exp_strb := (others => '1'); end if;
      if wdata /= wordval(f, widx) or wstrb /= exp_strb or (wlast = '1') /= (bidx = blen - 1) then
        errs := errs + 1;
        if errs <= 10 then
          report "W beat wrong: frame " & integer'image(f) & " word " & integer'image(widx) severity error;
        end if;
      end if;
      widx := widx + 1;
      bidx := bidx + 1;
    end if;
    mon_errs <= errs;
  end process;

  process (clk)
  begin
    if rising_edge(clk) then
      if wr_done = '1' then done_cnt <= done_cnt + 1; end if;
    end if;
  end process;

  ctrl : process
    variable errs, nw, k, t0, t1, n, got : natural := 0;
    variable tick : natural := 0;
    variable exp, init : std_logic_vector(63 downto 0);
    variable ls : std_logic_vector(7 downto 0);

    procedure step is                       -- 前進 1 clk，再等 1 ns 讓 DUT 輸出更新後才取樣 / 驅動
    begin
      wait until rising_edge(clk);
      tick := tick + 1;
      wait for 1 ns;
      if tick > 2_000_000 then              -- 任何等待卡住都會在這裡結束
        report "tb_ddr_writer FAIL: TIMEOUT" severity error;
        finish;
      end if;
    end procedure;
  begin
    for i in 1 to 10 loop step; end loop;
    rst <= '0';
    for f in 0 to 1 loop
      cur_f <= f;
      nw := nwords(SIZES(f));
      clear <= '1'; step; clear <= '0';
      base <= to_unsigned(BASES(f), 32);
      nb_s <= to_unsigned(SIZES(f), 23);
      start <= '1'; step; start <= '0';
      t0 := tick;

      -- 產生端
      for k in 0 to nw - 1 loop
        for i in 2 to PROD_PERIOD loop pp_wv <= '0'; step; end loop;
        while pp_wfree /= '1' loop pp_wv <= '0'; step; end loop;
        pp_wv <= '1';
        pp_wd <= wordval(f, k);
        if k = nw - 1 then pp_wl <= '1'; else pp_wl <= '0'; end if;
        step;
      end loop;
      pp_wv <= '0'; pp_wl <= '0';

      -- 等 wr_done
      n := 0;
      while done_cnt < f + 1 loop
        step; n := n + 1;
        if n > 100000 then report "TIMEOUT waiting wr_done" severity error; errs := errs + 1; exit; end if;
      end loop;
      t1 := tick;

      if to_integer(n_bursts) /= (nw + BANK - 1) / BANK then
        errs := errs + 1;
        report "burst count " & integer'image(to_integer(n_bursts)) & " exp "
               & integer'image((nw + BANK - 1) / BANK) severity error;
      end if;

      -- 讀回比對：每次最多 64 word
      k := 0;
      ls := last_strb(SIZES(f));
      while k < nw loop
        n := nw - k;
        if n > 64 then n := 64; end if;
        araddr <= std_logic_vector(to_unsigned(BASES(f) + 8 * k, 32));
        arlen  <= std_logic_vector(to_unsigned(n - 1, 8));
        arvalid <= '1';
        loop step; exit when arready = '0'; end loop;   -- 記憶體模型收下 AR 後 arready 變 0
        arvalid <= '0';
        got := 0;
        while got < n loop
          if rvalid = '1' then
            exp := wordval(f, k + got);
            if k + got = nw - 1 then          -- 最後一個 word：無效 byte 保留原值 mem(i) = i
              init := std_logic_vector(to_unsigned(BASES(f) / 8 + k + got, 64));
              for b in 0 to 7 loop
                if ls(b) = '0' then exp(8*b+7 downto 8*b) := init(8*b+7 downto 8*b); end if;
              end loop;
            end if;
            if rdata /= exp then
              errs := errs + 1;
              if errs <= 10 then
                report "readback mismatch frame " & integer'image(f) & " word " & integer'image(k + got) severity error;
              end if;
            end if;
            got := got + 1;
          end if;
          step;
        end loop;
        k := k + n;
      end loop;

      report "frame " & integer'image(f) & ": " & integer'image(SIZES(f)) & " B = " & integer'image(nw)
             & " words, " & integer'image(to_integer(n_bursts)) & " bursts, start -> wr_done "
             & integer'image(t1 - t0) & " clk";
    end loop;

    if wr_err /= '0' then errs := errs + 1; report "wr_err asserted" severity error; end if;
    if wlast_err /= '0' then errs := errs + 1; report "BFM wlast_err" severity error; end if;
    errs := errs + mon_errs;
    if errs = 0 then
      report "tb_ddr_writer BANK=" & integer'image(BANK) & " WGAP=" & integer'image(WGAP_PCT)
             & "% PROD=" & integer'image(PROD_PERIOD) & " PASS";
    else
      report "tb_ddr_writer FAIL: " & integer'image(errs) & " errors" severity error;
    end if;
    finish;
  end process;
end architecture;
