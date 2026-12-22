-- stereo_ip 整張影像測試（CPU 經 AXI4-Lite 控制，影像從 AXI 記憶體模型讀入、視差寫回）
--   記憶體模型初始內容 MEM_FILE：左圖在 SRC_L、右圖在 SRC_R（golden model memimg 產生）
--   CPU 端（照 Linux 驅動程式的流程）：寫 SRC_L / SRC_R / DST / WIDTH / HEIGHT、INT_ENABLE = DONE、CTRL.START，
--     等 irq，讀 STATUS、INT_STATUS、PPA 計數器，W1C 清中斷；同一張影像連跑 RUNS 次（測重新啟動與計數器清除）
--   監看 AXI 寫入：每個 WSTRB 有效的 byte，位址換算成像素編號，和 golden model 的視差（EXP_FILE）比對；
--     不能寫到視差圖範圍外，每個像素剛好寫一次
--   檢查：所有 byte 相同、STATUS = DONE（沒有錯誤）、burst 數、記憶體模型 wlast_err = 0
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.all;

entity tb_stereo_ip is
  generic (
    MEM_FILE : string   := "vectors/tsukuba_40x24_mem.txt";
    EXP_FILE : string   := "vectors/tsukuba_40x24_d128_exp.txt";
    W        : positive := 40;
    H        : positive := 24;
    GAP_PCT  : natural  := 0;       -- 記憶體 R 隨機空拍
    WGAP_PCT : natural  := 0;       -- 記憶體 wready 隨機空拍
    RUNS     : positive := 2;
    AGGR     : boolean  := false;  -- AGG.AGGR（EXP_FILE 用 stream --aggr 產生）
    DLIM     : natural  := 0;       -- AGG.DLIM（EXP_FILE 用 stream --dlim N 產生）
    UNIQ     : natural  := 0;       -- FILT.UNIQ（EXP_FILE 用 stream --uniq U 產生）
    TEX      : natural  := 0;       -- FILT.TEX（EXP_FILE 用 stream --tex T 產生）
    LR       : boolean  := false    -- FILT.LR（EXP_FILE 用 stream --lr 產生）
  );
end entity;

architecture sim of tb_stereo_ip is
  constant T      : time := 6.667 ns;     -- 150 MHz
  constant BANK   : positive := 32;
  constant SRC_L  : natural := 16#010000#;
  constant SRC_R  : natural := 16#040000#;
  constant DST    : natural := 16#080000#;
  constant NPIX   : natural := W * H;
  constant NWORDS : natural := (NPIX + 7) / 8;
  constant MAXPIX : natural := 1280 * 720;

  signal clk     : std_logic := '0';
  signal aresetn : std_logic := '0';

  -- AXI4-Lite
  signal awaddr, araddr : std_logic_vector(6 downto 0) := (others => '0');
  signal awvalid, wvalid, bready, arvalid, rready : std_logic := '0';
  signal awready, wready, bvalid, arready, rvalid : std_logic;
  signal wdata  : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb  : std_logic_vector(3 downto 0) := (others => '1');
  signal bresp, rresp : std_logic_vector(1 downto 0);
  signal rdata  : std_logic_vector(31 downto 0);
  signal irq    : std_logic;

  -- AXI4 Master ↔ 記憶體模型
  signal m_araddr, m_awaddr : std_logic_vector(31 downto 0);
  signal m_arlen, m_awlen   : std_logic_vector(7 downto 0);
  signal m_arsize, m_awsize : std_logic_vector(2 downto 0);
  signal m_arburst, m_awburst : std_logic_vector(1 downto 0);
  signal m_arcache, m_awcache : std_logic_vector(3 downto 0);
  signal m_arprot, m_awprot   : std_logic_vector(2 downto 0);
  signal m_arvalid, m_arready, m_rlast, m_rvalid, m_rready : std_logic;
  signal m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready : std_logic;
  signal m_rdata, m_wdata : std_logic_vector(63 downto 0);
  signal m_rresp, m_bresp : std_logic_vector(1 downto 0);
  signal m_wstrb : std_logic_vector(7 downto 0);
  signal wlast_err : std_logic;

  signal cyc       : natural := 0;
  signal run_id    : natural := 0;
  signal mon_errs  : natural := 0;
  signal mon_bytes : natural := 0;
  signal exp_ready : boolean := false;
begin
  clk <= not clk after T / 2;

  dut : entity work.stereo_ip
    generic map (D => 128, MAX_W => 1280, AGG_W => 512, BANK => BANK)
    port map (
      aclk => clk, aresetn => aresetn,
      s_axi_awaddr => awaddr, s_axi_awvalid => awvalid, s_axi_awready => awready,
      s_axi_wdata => wdata, s_axi_wstrb => wstrb, s_axi_wvalid => wvalid, s_axi_wready => wready,
      s_axi_bresp => bresp, s_axi_bvalid => bvalid, s_axi_bready => bready,
      s_axi_araddr => araddr, s_axi_arvalid => arvalid, s_axi_arready => arready,
      s_axi_rdata => rdata, s_axi_rresp => rresp, s_axi_rvalid => rvalid, s_axi_rready => rready,
      m_axi_araddr => m_araddr, m_axi_arlen => m_arlen, m_axi_arsize => m_arsize, m_axi_arburst => m_arburst,
      m_axi_arcache => m_arcache, m_axi_arprot => m_arprot, m_axi_arvalid => m_arvalid, m_axi_arready => m_arready,
      m_axi_rdata => m_rdata, m_axi_rresp => m_rresp, m_axi_rlast => m_rlast, m_axi_rvalid => m_rvalid,
      m_axi_rready => m_rready,
      m_axi_awaddr => m_awaddr, m_axi_awlen => m_awlen, m_axi_awsize => m_awsize, m_axi_awburst => m_awburst,
      m_axi_awcache => m_awcache, m_axi_awprot => m_awprot, m_axi_awvalid => m_awvalid, m_axi_awready => m_awready,
      m_axi_wdata => m_wdata, m_axi_wstrb => m_wstrb, m_axi_wlast => m_wlast, m_axi_wvalid => m_wvalid,
      m_axi_wready => m_wready, m_axi_bresp => m_bresp, m_axi_bvalid => m_bvalid, m_axi_bready => m_bready,
      irq => irq);

  mem : entity work.axi_mem_bfm
    generic map (WORDS => 2**17, RD_LAT => 24, WR_LAT => 8, GAP_PCT => GAP_PCT, WGAP_PCT => WGAP_PCT,
                 INIT_FILE => MEM_FILE)
    port map (clk => clk,
              s_araddr => m_araddr, s_arlen => m_arlen, s_arvalid => m_arvalid, s_arready => m_arready,
              s_rdata => m_rdata, s_rresp => m_rresp, s_rlast => m_rlast, s_rvalid => m_rvalid, s_rready => m_rready,
              s_awaddr => m_awaddr, s_awlen => m_awlen, s_awvalid => m_awvalid, s_awready => m_awready,
              s_wdata => m_wdata, s_wstrb => m_wstrb, s_wlast => m_wlast, s_wvalid => m_wvalid, s_wready => m_wready,
              s_bresp => m_bresp, s_bvalid => m_bvalid, s_bready => m_bready, wlast_err => wlast_err);

  process (clk)
  begin
    if rising_edge(clk) then cyc <= cyc + 1; end if;
  end process;

  -- 監看 AXI 寫入，逐 byte 比對 golden model
  monitor : process
    type int_mem is array (0 to MAXPIX - 1) of integer;
    variable exp   : int_mem;
    file f         : text open read_mode is EXP_FILE;
    variable l     : line;
    variable addr, idx, errs, nbytes, last_run : natural := 0;
    variable seen  : std_logic_vector(0 to MAXPIX - 1);
    variable got   : natural;
  begin
    for i in 0 to NPIX - 1 loop
      readline(f, l); read(l, exp(i));
    end loop;
    seen := (others => '0');
    exp_ready <= true;
    loop
      wait until rising_edge(clk);
      if run_id /= last_run then               -- 新的一次：重新計數
        last_run := run_id; nbytes := 0; seen := (others => '0');
      end if;
      if m_awvalid = '1' and m_awready = '1' then
        addr := to_integer(unsigned(m_awaddr));
      end if;
      if m_wvalid = '1' and m_wready = '1' then
        for b in 0 to 7 loop
          if m_wstrb(b) = '1' then
            if addr + b < DST or addr + b >= DST + NPIX then
              errs := errs + 1;
              report "write outside disparity map at byte address " & integer'image(addr + b) severity error;
            else
              idx := addr + b - DST;
              got := to_integer(unsigned(m_wdata(8*b+7 downto 8*b)));
              if seen(idx) = '1' then
                errs := errs + 1;
                report "pixel " & integer'image(idx) & " written twice" severity error;
              end if;
              seen(idx) := '1';
              nbytes := nbytes + 1;
              if got /= exp(idx) then
                errs := errs + 1;
                if errs <= 10 then
                  report "MISMATCH pixel " & integer'image(idx) & " (x=" & integer'image(idx mod W) & ", y="
                         & integer'image(idx / W) & ") got " & integer'image(got) & " exp "
                         & integer'image(exp(idx)) severity error;
                end if;
              end if;
            end if;
          end if;
        end loop;
        addr := addr + 8;
      end if;
      mon_errs  <= errs;
      mon_bytes <= nbytes;
    end loop;
  end process;

  cpu : process
    variable errs : natural := 0;
    variable v    : std_logic_vector(31 downto 0);
    variable t0, t1, n : natural;
    variable cycles, in_wait, out_blk, rdb, wrb : natural;

    procedure tick(k : natural := 1) is
    begin
      for i in 1 to k loop wait until rising_edge(clk); end loop;
    end procedure;

    procedure guard(k : inout natural; what : string) is
    begin
      k := k + 1;
      if k > 100 then
        report what & " timeout" severity error;
        report "tb_stereo_ip FAIL: AXI4-Lite handshake timeout" severity error;
        finish;
      end if;
    end procedure;

    procedure check(name : string; got, exp : natural) is
    begin
      if got /= exp then
        errs := errs + 1;
        report name & " got " & integer'image(got) & " exp " & integer'image(exp) severity error;
      end if;
    end procedure;

    procedure wr(a : natural; d : natural; hi : std_logic := '0') is   -- hi = bit 31
      variable aw_ok, w_ok : boolean := false;
      variable k : natural := 0;
    begin
      awaddr <= std_logic_vector(to_unsigned(a, 7));
      wdata  <= std_logic_vector(to_unsigned(d, 32));
      wdata(31) <= hi;
      wstrb  <= "1111";
      awvalid <= '1'; wvalid <= '1';
      while not (aw_ok and w_ok) loop
        tick;
        if awvalid = '1' and awready = '1' then aw_ok := true; awvalid <= '0'; end if;
        if wvalid = '1' and wready = '1' then w_ok := true; wvalid <= '0'; end if;
        guard(k, "AW/W");
      end loop;
      k := 0;
      bready <= '1';
      loop
        tick;
        exit when bvalid = '1';
        guard(k, "B");
      end loop;
      bready <= '0';
    end procedure;

    procedure rd(a : natural; d : out std_logic_vector(31 downto 0)) is
      variable k : natural := 0;
    begin
      araddr  <= std_logic_vector(to_unsigned(a, 7));
      arvalid <= '1';
      loop
        tick;
        exit when arready = '1';
        guard(k, "AR");
      end loop;
      arvalid <= '0';
      k := 0;
      rready <= '1';
      loop
        tick;
        exit when rvalid = '1';
        guard(k, "R");
      end loop;
      d := rdata;
      rready <= '0';
    end procedure;
  begin
    wait until exp_ready;
    tick(10);
    aresetn <= '1';
    tick(5);

    for run in 1 to RUNS loop
      run_id <= run;
      wr(16#10#, SRC_L);
      wr(16#14#, SRC_R);
      wr(16#18#, DST);
      wr(16#1C#, W);
      wr(16#20#, H);
      wr(16#0C#, 1);                       -- INT_ENABLE = DONE
      if AGGR then
        wr(16#3C#, DLIM * 2**24 + 16#10000#);   -- AGG.AGGR = 1
      else
        wr(16#3C#, DLIM * 2**24);
      end if;
      if LR then
        wr(16#58#, TEX * 2**16 + UNIQ, hi => '1');   -- FILT，bit 31 LR
      else
        wr(16#58#, TEX * 2**16 + UNIQ);    -- FILT
      end if;
      wr(16#00#, 1);                       -- START
      t0 := cyc;
      n := 0;
      while irq /= '1' loop
        tick; n := n + 1;
        if n > 20 * NPIX + 100000 then
          report "tb_stereo_ip FAIL: TIMEOUT waiting irq" severity error;
          finish;
        end if;
      end loop;
      t1 := cyc;

      rd(16#04#, v); check("STATUS (DONE only)", to_integer(unsigned(v)), 2);
      rd(16#08#, v); check("INT_STATUS", to_integer(unsigned(v)), 1);
      rd(16#28#, v); cycles  := to_integer(unsigned(v));
      rd(16#2C#, v); rdb     := to_integer(unsigned(v));
      rd(16#30#, v); wrb     := to_integer(unsigned(v));
      rd(16#34#, v); in_wait := to_integer(unsigned(v));
      rd(16#38#, v); out_blk := to_integer(unsigned(v));
      check("RD_BURSTS", rdb, 2 * ((NWORDS + BANK - 1) / BANK));
      check("WR_BURSTS", wrb, (NWORDS + BANK - 1) / BANK);
      check("bytes written", mon_bytes, NPIX);
      wr(16#08#, 1);                       -- W1C
      tick(2);
      if irq /= '0' then errs := errs + 1; report "irq not cleared" severity error; end if;

      report "run " & integer'image(run) & ": " & integer'image(W) & "x" & integer'image(H)
             & "  CYCLES " & integer'image(cycles) & " (" & integer'image(cycles * 1000 / NPIX) & " clk/kpx)"
             & "  IN_WAIT " & integer'image(in_wait) & "  OUT_BLOCKED " & integer'image(out_blk)
             & "  RD_BURSTS " & integer'image(rdb) & "  WR_BURSTS " & integer'image(wrb)
             & "  START->irq " & integer'image(t1 - t0) & " clk";
      tick(20);
    end loop;

    if wlast_err /= '0' then errs := errs + 1; report "BFM wlast_err" severity error; end if;
    errs := errs + mon_errs;
    if errs = 0 then
      report "tb_stereo_ip " & integer'image(W) & "x" & integer'image(H) & " GAP=" & integer'image(GAP_PCT)
             & "% WGAP=" & integer'image(WGAP_PCT) & "% PASS: " & integer'image(RUNS) & " runs, all "
             & integer'image(NPIX) & " pixels match";
    else
      report "tb_stereo_ip FAIL: " & integer'image(errs) & " errors" severity error;
    end if;
    finish;
  end process;
end architecture;
