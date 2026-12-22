-- stereo_ip 校正模式（RECT.EN = 1）整張影像測試
--   記憶體模型初始內容 MEM_FILE（rect_golden.py memimg 產生）：未校正左右圖在 RAW_L、RAW_R，查表在 MAP_L、MAP_R
--   CPU 端照 Linux application 的流程寫暫存器、START、等 irq；連跑 4 次：
--     1. RECT.EN = 1              期望 SRC_L = 校正左圖、SRC_R = 校正右圖、DST = 視差（9x9 代價聚合）
--     2. RECT.EN = 1、MIRROR = 1  期望 SRC_L = 校正右圖翻轉、SRC_R = 校正左圖翻轉、DST = 右基準視差
--     3. 同 1（MIRROR 之後回到一般模式）
--     4. RECT.EN = 0              只算視差，輸入是第 3 次寫回 SRC_L、SRC_R 的校正影像，期望 DST 同 1，且不寫 SRC_L、SRC_R
--   監看 AXI 寫入：三個區域的每個 byte 都和期望值（EXP_FILE：一般、MIRROR 各三張）比對，每個像素剛好寫一次
--   RECT_K 可改小（例如 32），測原圖列快取接近滿的情況
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.all;

entity tb_stereo_rect is
  generic (
    MEM_FILE : string   := "vectors/rect_48x32_mem.txt";
    EXP_FILE : string   := "vectors/rect_48x32_exp.txt";
    W        : positive := 48;
    H        : positive := 32;
    GAP_PCT  : natural  := 0;
    WGAP_PCT : natural  := 0;
    RECT_K   : positive := 64
  );
end entity;

architecture sim of tb_stereo_rect is
  constant T      : time := 7.0 ns;       -- 142.86 MHz
  constant BANK   : positive := 32;
  -- 與 rect_golden.py 相同
  constant SRC_L  : natural := 16#000000#;
  constant SRC_R  : natural := 16#020000#;
  constant DST    : natural := 16#040000#;
  constant RAW_L  : natural := 16#060000#;
  constant RAW_R  : natural := 16#080000#;
  constant MAP_L  : natural := 16#0A0000#;
  constant MAP_R  : natural := 16#100000#;
  constant NPIX   : natural := W * H;
  constant NWORDS : natural := (NPIX + 7) / 8;
  constant RUNS   : positive := 4;

  signal clk     : std_logic := '0';
  signal aresetn : std_logic := '0';

  signal awaddr, araddr : std_logic_vector(6 downto 0) := (others => '0');
  signal awvalid, wvalid, bready, arvalid, rready : std_logic := '0';
  signal awready, wready, bvalid, arready, rvalid : std_logic;
  signal wdata  : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb  : std_logic_vector(3 downto 0) := (others => '1');
  signal bresp, rresp : std_logic_vector(1 downto 0);
  signal rdata  : std_logic_vector(31 downto 0);
  signal irq    : std_logic;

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

  -- 每次的模式：0 = 一般、1 = MIRROR、2 = 不校正
  type mode_arr is array (1 to RUNS) of natural;
  constant MODE : mode_arr := (0, 1, 0, 2);
begin
  clk <= not clk after T / 2;

  dut : entity work.stereo_ip
    generic map (D => 128, MAX_W => 1280, AGG_W => 512, BANK => BANK, RECT_W => 640, RECT_K => RECT_K)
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
    generic map (WORDS => 2**18, RD_LAT => 24, WR_LAT => 8, GAP_PCT => GAP_PCT, WGAP_PCT => WGAP_PCT,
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

  -- 監看 AXI 寫入，逐 byte 比對：區域 0 = SRC_L、1 = SRC_R、2 = DST
  monitor : process
    type int_mem is array (0 to 6 * NPIX - 1) of integer;   -- [一般 L、R、D][MIRROR L、R、D]
    variable exp   : int_mem;
    file f         : text open read_mode is EXP_FILE;
    variable l     : line;
    variable addr, idx, reg, errs, nbytes, last_run, set, got, e : natural := 0;
    variable seen  : std_logic_vector(0 to 3 * NPIX - 1);
    constant BASES : integer_vector(0 to 2) := (SRC_L, SRC_R, DST);
    variable a     : natural;
    variable found : boolean;
  begin
    for i in 0 to 6 * NPIX - 1 loop
      readline(f, l); read(l, exp(i));
    end loop;
    seen := (others => '0');
    exp_ready <= true;
    loop
      wait until rising_edge(clk);
      if run_id /= last_run then
        last_run := run_id; nbytes := 0; seen := (others => '0');
      end if;
      set := 0;
      if run_id >= 1 then if MODE(run_id) = 1 then set := 1; end if; end if;
      if m_awvalid = '1' and m_awready = '1' then
        addr := to_integer(unsigned(m_awaddr));
      end if;
      if m_wvalid = '1' and m_wready = '1' then
        for b in 0 to 7 loop
          if m_wstrb(b) = '1' then
            a := addr + b;
            found := false;
            for r in 0 to 2 loop
              if a >= BASES(r) and a < BASES(r) + NPIX then
                found := true; reg := r; idx := a - BASES(r);
              end if;
            end loop;
            if not found or (MODE(run_id) = 2 and reg /= 2) then
              errs := errs + 1;
              report "unexpected write at byte address " & integer'image(a) severity error;
            else
              got := to_integer(unsigned(m_wdata(8*b+7 downto 8*b)));
              e := exp(set * 3 * NPIX + reg * NPIX + idx);
              if seen(reg * NPIX + idx) = '1' then
                errs := errs + 1;
                report "region " & integer'image(reg) & " pixel " & integer'image(idx) & " written twice"
                  severity error;
              end if;
              seen(reg * NPIX + idx) := '1';
              nbytes := nbytes + 1;
              if got /= e then
                errs := errs + 1;
                if errs <= 10 then
                  report "MISMATCH run " & integer'image(run_id) & " region " & integer'image(reg)
                         & " (x=" & integer'image(idx mod W) & ", y=" & integer'image(idx / W) & ") got "
                         & integer'image(got) & " exp " & integer'image(e) severity error;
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
    variable cycles, rcyc, rdb, wrb : natural;

    procedure tick(k : natural := 1) is
    begin
      for i in 1 to k loop wait until rising_edge(clk); end loop;
    end procedure;

    procedure guard(k : inout natural; what : string) is
    begin
      k := k + 1;
      if k > 100 then
        report what & " timeout" severity error;
        report "tb_stereo_rect FAIL: AXI4-Lite handshake timeout" severity error;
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

    procedure wr(a : natural; d : natural) is
      variable aw_ok, w_ok : boolean := false;
      variable k : natural := 0;
    begin
      awaddr <= std_logic_vector(to_unsigned(a, 7));
      wdata  <= std_logic_vector(to_unsigned(d, 32));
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

    rd(16#40#, v);
    check("RECT.K", to_integer(unsigned(v(15 downto 8))), RECT_K);
    check("RECT.RECT_W", to_integer(unsigned(v(31 downto 16))), 640);

    for run in 1 to RUNS loop
      run_id <= run;
      wr(16#10#, SRC_L);
      wr(16#14#, SRC_R);
      wr(16#18#, DST);
      wr(16#1C#, W);
      wr(16#20#, H);
      wr(16#0C#, 1);                         -- INT_ENABLE = DONE
      wr(16#3C#, 16#10000#);                 -- AGG.AGGR = 1
      wr(16#44#, RAW_L);
      wr(16#48#, RAW_R);
      wr(16#4C#, MAP_L);
      wr(16#50#, MAP_R);
      case MODE(run) is
        when 0      => wr(16#40#, 1);
        when 1      => wr(16#40#, 3);
        when others => wr(16#40#, 0);
      end case;
      wr(16#00#, 1);                         -- START
      t0 := cyc;
      n := 0;
      while irq /= '1' loop
        tick; n := n + 1;
        if n > 40 * NPIX + 200000 then
          report "tb_stereo_rect FAIL: TIMEOUT waiting irq (run " & integer'image(run) & ")" severity error;
          finish;
        end if;
      end loop;
      t1 := cyc;

      rd(16#04#, v); check("STATUS (DONE only)", to_integer(unsigned(v)), 2);
      rd(16#08#, v); check("INT_STATUS", to_integer(unsigned(v)), 1);
      rd(16#28#, v); cycles := to_integer(unsigned(v));
      rd(16#2C#, v); rdb    := to_integer(unsigned(v));
      rd(16#30#, v); wrb    := to_integer(unsigned(v));
      rd(16#54#, v); rcyc   := to_integer(unsigned(v));
      check("RD_BURSTS (matching only)", rdb, 2 * ((NWORDS + BANK - 1) / BANK));
      check("WR_BURSTS (matching only)", wrb, (NWORDS + BANK - 1) / BANK);
      if MODE(run) = 2 then
        check("bytes written", mon_bytes, NPIX);
        check("RECT_CYCLES", rcyc, 0);
      else
        check("bytes written", mon_bytes, 3 * NPIX);
      end if;
      wr(16#08#, 1);
      tick(2);
      if irq /= '0' then errs := errs + 1; report "irq not cleared" severity error; end if;

      report "run " & integer'image(run) & " mode " & integer'image(MODE(run)) & ": "
             & integer'image(W) & "x" & integer'image(H)
             & "  CYCLES " & integer'image(cycles) & "  RECT_CYCLES " & integer'image(rcyc)
             & " (" & integer'image(rcyc * 1000 / (2 * NPIX)) & " clk/kpx per image)"
             & "  START->irq " & integer'image(t1 - t0) & " clk";
      tick(20);
    end loop;

    -- 寬度不是 8 的倍數：CFG_ERR
    wr(16#1C#, W - 4);
    wr(16#40#, 1);
    wr(16#0C#, 3);
    wr(16#00#, 1);
    tick(5);
    rd(16#04#, v); check("STATUS.CFG_ERR (width not multiple of 8)", to_integer(unsigned(v(4 downto 4))), 1);
    rd(16#08#, v); check("INT_STATUS.ERR", to_integer(unsigned(v(1 downto 1))), 1);

    if wlast_err /= '0' then errs := errs + 1; report "BFM wlast_err" severity error; end if;
    errs := errs + mon_errs;
    if errs = 0 then
      report "tb_stereo_rect " & integer'image(W) & "x" & integer'image(H) & " K=" & integer'image(RECT_K)
             & " GAP=" & integer'image(GAP_PCT) & "% WGAP=" & integer'image(WGAP_PCT) & "% PASS: "
             & integer'image(RUNS) & " runs, rectified L/R + disparity all match";
    else
      report "tb_stereo_rect FAIL: " & integer'image(errs) & " errors" severity error;
    end if;
    finish;
  end process;
end architecture;
